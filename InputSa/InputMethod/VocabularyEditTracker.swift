import AppKit
import ApplicationServices
import Carbon
import NaturalLanguage

/// After a dictation is pasted, watches the same field for a short while and
/// reports a small fix the user made to it (see `VocabularyLearning`).
///
/// Safety and privacy contract:
/// - Starts only when the switch is on, the app is not excluded (the screen
///   context exclusion list, password managers built in), secure keyboard
///   entry is off, the target is not a password field, and the element
///   belongs to the app the text was delivered to.
/// - Reads only that one element's value, on a background queue, at most
///   every 1 s for 90 s. Secure input, a password subrole, focus moving to
///   another element, another app coming forward, the app quitting, or the
///   next dictation stop it at once.
/// - A fix is saved only when the user is done with the field (sent or
///   cleared, focus or app left, time up), from its final state; secure
///   input, a password field, a rewrite or the next dictation drop it.
/// - Field text stays in memory for the comparison and is dropped when
///   tracking ends. The log records lengths and outcomes, never text.
/// - Habit examples: while a field is tracked the event tap reports the time
///   of real key presses (Return or not, nothing else). A field that empties
///   counts as sent only after a Return; what was sent is the field read at
///   that Return (or the last read when nothing was typed since). Such a
///   dictation, unchanged or edited by the user, is handed to `onVerified`;
///   anything doubtful is dropped.
final class VocabularyEditTracker {
    static let enabledKey = "com.inputsa.autoVocabulary"

    /// Unset means on (the user asked for this feature).
    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) == nil ? true : defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, _ defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }

    static let watchDuration: TimeInterval = 90
    static let pollInterval: TimeInterval = 1.0
    /// The paste is an asynchronous ⌘V; give it time to land.
    static let firstReadDelay: TimeInterval = 0.8
    /// Polls in a row with an unchanged value before an edit is judged
    /// (so a word half-typed or still in the input method is not).
    static let settledPolls = 2
    static let maxBaselineTries = 3
    /// Longer fields are not tracked (UTF-16 units).
    static let maxFieldUnits = 20_000
    static let maxDictation = 2_000

    /// Called on the main thread with the pairs learned from one dictation.
    var onLearned: (([VocabularyLearning.Pair]) -> Void)?
    /// Called on the main thread when a dictation was sent as is, or after
    /// the user's own edit (see `HabitExamples.judge`). Never for anything
    /// doubtful: a field that emptied without Return, a rewrite, and so on.
    var onVerified: ((HabitExample) -> Void)?

    /// Key timing from the event tap, kept only while a field is tracked.
    /// Times only, never which key beyond "Return or not".
    private let keyLock = NSLock()
    private var keysActive = false
    private var lastKeyAt: Date?
    private var lastReturnAt: Date?
    /// The latest other key before that Return.
    private var keyBeforeReturnAt: Date?

    private let queue = DispatchQueue(label: "com.inputsa.vocabulary-edit", qos: .utility)
    /// Queue only.
    private var session: Session?
    private var observers: [NSObjectProtocol] = []

    private final class Session {
        let element: AXUIElement
        let pid: pid_t
        let injected: String
        let started = Date()
        var baseline: String?
        var last: String?
        var unchanged = 0
        var judged: String?
        var baselineTries = 0
        /// Pairs from the latest settled value; saved only when tracking ends
        /// normally, so a fix the user undoes or changes again is not kept.
        var pending: [VocabularyLearning.Pair] = []
        /// Recognized text given to the polish model, and the app.
        let source: String
        let bundleID: String?
        /// Time of the latest read that found text in the field.
        var lastReadAt: Date?
        /// Field read right after a Return key (before the app may clear it).
        var returnSnapshot: (text: String, at: Date)?
        /// Vocabulary learning gave up on this field (the reason); tracking
        /// continues only to judge the send.
        var vocabularyStopped: String?
        /// Cleanup style and prompt the dictation was polished with.
        let style: String
        init(element: AXUIElement, pid: pid_t, injected: String, source: String, bundleID: String?, style: String) {
            self.style = style
            self.element = element
            self.pid = pid
            self.injected = injected
            self.source = source
            self.bundleID = bundleID
        }
    }

    init() {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            self?.queue.async { if let s = self?.session, s.pid != pid { self?.end(s, "another app came forward", keep: true) } }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            self?.queue.async { if let s = self?.session, s.pid == pid { self?.end(s, "app quit", keep: true) } }
        })
    }

    deinit {
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

    /// Main thread, right after the text was pasted into `element`.
    func start(element: AXUIElement?, pid: pid_t?, bundleID: String?, injected: String, source: String, style: String) {
        stop("replaced")
        guard Self.isEnabled() || HabitExamples.isEnabled() else { return }
        func skip(_ reason: String) { inputSaLog("auto vocabulary: not tracking (\(reason))") }
        guard let element = element, let pid = pid else { return skip("no target element") }
        guard !ScreenContextPolicy.isExcluded(bundleID: bundleID) else { return skip("excluded app") }
        guard AXIsProcessTrusted() else { return skip("no accessibility permission") }
        guard !IsSecureEventInputEnabled() else { return skip("secure input") }
        guard (VocabularyLearning.minTerm...Self.maxDictation).contains(injected.count) else {
            return skip("dictation length \(injected.count)")
        }
        var elementPID: pid_t = 0
        guard AXUIElementGetPid(element, &elementPID) == .success, elementPID == pid else {
            return skip("element not in the delivered app")
        }
        let session = Session(element: element, pid: pid, injected: injected, source: source, bundleID: bundleID,
                              style: style)
        queue.async {
            // After the previous session's end (same queue), which clears these.
            self.keyLock.lock()
            self.keysActive = true; self.lastKeyAt = nil; self.lastReturnAt = nil; self.keyBeforeReturnAt = nil
            self.keyLock.unlock()
            self.session = session
            self.schedule(session, after: Self.firstReadDelay)
        }
    }

    /// Any thread. Ends tracking without saving (next dictation, shutdown).
    func stop(_ reason: String) {
        queue.async { if let s = self.session { self.end(s, reason) } }
    }

    /// Event-tap thread, hardware key-downs only. Costs a lock while no
    /// field is tracked; a Return also reads the field once, in the background.
    func noteKeyDown(isReturn: Bool) {
        keyLock.lock()
        guard keysActive else { keyLock.unlock(); return }
        if isReturn { lastReturnAt = Date(); keyBeforeReturnAt = lastKeyAt } else { lastKeyAt = Date() }
        keyLock.unlock()
        if isReturn { queue.async { [weak self] in self?.snapshotAtReturn() } }
    }

    // MARK: - Queue only

    /// Reads the field as the Return arrives, with the same checks as a poll.
    private func snapshotAtReturn() {
        guard let s = session, !IsSecureEventInputEnabled() else { return }
        let at = Date()
        if case .text(let text) = read(s) { s.returnSnapshot = (text, at) }
    }

    private enum Read {
        case text(String)
        case failed(String, keep: Bool)
    }

    /// Focus, password subrole and value of the tracked element.
    private func read(_ s: Session) -> Read {
        let app = AXUIElementCreateApplication(s.pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        AXUIElementSetMessagingTimeout(s.element, 0.25)
        var raw: AnyObject?
        let focusResult = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &raw)
        guard focusResult == .success, let focused = raw, CFGetTypeID(focused) == AXUIElementGetTypeID(),
              CFEqual(focused, s.element) else {
            return .failed(focusResult == .success ? "focus left the field" : "focus unreadable (\(focusResult.rawValue))",
                           keep: true)
        }
        var subrole: AnyObject?
        let subroleResult = AXUIElementCopyAttributeValue(s.element, kAXSubroleAttribute as CFString, &subrole)
        switch subroleResult {
        case .success where (subrole as? String) == (kAXSecureTextFieldSubrole as String):
            return .failed("password field", keep: false)
        case .success, .noValue, .attributeUnsupported:
            break
        default:
            return .failed("subrole unreadable (\(subroleResult.rawValue))", keep: false)
        }
        var value: AnyObject?
        let valueResult = AXUIElementCopyAttributeValue(s.element, kAXValueAttribute as CFString, &value)
        guard valueResult == .success, let text = value as? String else {
            return .failed("value unreadable (\(valueResult.rawValue))", keep: true)
        }
        guard (text as NSString).length <= Self.maxFieldUnits else { return .failed("field too long", keep: false) }
        return .text(text)
    }

    /// The field emptied. It counts as sent only when a Return came after
    /// the last read that still had text; the text sent is the read taken at
    /// that Return, or the last read when nothing was typed after it.
    /// Everything else is unknown and is not used.
    private func judgeSend(_ s: Session, baseline: String) {
        keyLock.lock()
        let returnAt = lastReturnAt, keyAt = keyBeforeReturnAt, latestKey = lastKeyAt
        keyLock.unlock()
        func unknown(_ reason: String) { inputSaLog("habit example: not used (\(reason))") }
        guard HabitExamples.isEnabled() else { return }
        guard let readAt = s.lastReadAt, let returned = returnAt, returned >= readAt else {
            return unknown("emptied without Return")
        }
        // A key after the Return (select-all and delete after an input-method
        // commit, say) makes the Return doubtful.
        if let latest = latestKey, latest > returned { return unknown("key after Return") }
        var sentText: String?
        if let snapshot = s.returnSnapshot, snapshot.at >= returned,
           !snapshot.text.allSatisfy({ $0.isWhitespace }) {
            sentText = snapshot.text
        } else if keyAt.map({ $0 < readAt }) ?? true, let last = s.last {
            sentText = last
        }
        guard let sent = sentText else { return unknown("typed after the last read") }
        let example: HabitExample
        switch HabitExamples.judge(injected: s.injected, baseline: baseline, sent: sent) {
        case .sentUnmodified:
            example = HabitExample(appBundleID: s.bundleID, style: s.style, source: s.source, final: s.injected,
                                   outcome: .sentUnmodified)
        case .edited(let text):
            example = HabitExample(appBundleID: s.bundleID, style: s.style, source: s.source, final: text, outcome: .edited)
        case .unknown(let reason):
            return unknown(reason)
        }
        inputSaLog("habit example: \(example.outcome.rawValue) (source \(example.source.count), final \(example.final.count) chars)")
        DispatchQueue.main.async { [weak self] in self?.onVerified?(example) }
    }

    /// `keep`: the user finished with the field normally (sent, left, time
    /// up), so the last settled fix is saved. Otherwise it is dropped.
    private func end(_ s: Session, _ reason: String, keep: Bool = false, pairs: [VocabularyLearning.Pair]? = nil) {
        guard session === s else { return }
        session = nil
        keyLock.lock(); keysActive = false; lastKeyAt = nil; lastReturnAt = nil; keyBeforeReturnAt = nil; keyLock.unlock()
        let learned = keep && Self.isEnabled() ? (pairs ?? s.pending) : []
        let sizes = learned.map { "\($0.wrong.count)→\($0.correct.count)" }.joined(separator: ",")
        inputSaLog("auto vocabulary: stopped (\(reason), \(Int(Date().timeIntervalSince(s.started))) s)"
            + (learned.isEmpty ? (s.pending.isEmpty ? "" : ", fix dropped") : ", learned \(learned.count) [\(sizes) chars]"))
        if !learned.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.onLearned?(learned) }
        }
    }

    private func schedule(_ s: Session, after delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.poll(s) }
    }

    private func poll(_ s: Session) {
        guard session === s else { return }
        guard Date().timeIntervalSince(s.started) < Self.watchDuration else { return end(s, "time limit", keep: true) }
        guard !IsSecureEventInputEnabled() else { return end(s, "secure input") }

        let text: String
        switch read(s) {
        case .text(let value): text = value
        case .failed(let reason, let keep): return end(s, reason, keep: keep)
        }

        guard let baseline = s.baseline else {
            if text.contains(s.injected) {
                s.baseline = text
                s.last = text
                s.lastReadAt = Date()
                inputSaLog("auto vocabulary: tracking (field \(text.count) chars, dictation \(s.injected.count))")
            } else {
                s.baselineTries += 1
                if s.baselineTries >= Self.maxBaselineTries { return end(s, "dictated text not found in field") }
            }
            return schedule(s, after: Self.pollInterval)
        }

        // Sent or cleared: what was there last is final, settled or not
        // (a chat field empties the moment the user presses Return).
        if text.allSatisfy({ $0.isWhitespace }) {
            judgeSend(s, baseline: baseline)
            guard Self.isEnabled(), s.vocabularyStopped == nil,
                  let final = s.last, !final.allSatisfy({ $0.isWhitespace }), final != baseline else {
                return end(s, "field cleared or sent")
            }
            if case .learned(let pairs) = VocabularyLearning.evaluate(injected: s.injected, baseline: baseline,
                                                                       current: final, tokens: Self.wordTokens) {
                return end(s, "field cleared or sent", keep: true, pairs: pairs)
            }
            return end(s, "field cleared or sent")
        }
        s.lastReadAt = Date()
        if text == s.last {
            s.unchanged += 1
        } else {
            s.unchanged = 0
            s.last = text
        }
        if s.unchanged >= Self.settledPolls, s.judged != text {
            s.judged = text
            if !Self.isEnabled() || s.vocabularyStopped != nil {
                // Only watching for the send (habit examples).
            } else if text == baseline {
                s.pending = []   // the edit was undone
            } else {
                switch VocabularyLearning.evaluate(injected: s.injected, baseline: baseline, current: text,
                                                   tokens: Self.wordTokens) {
                case .learned(let pairs):
                    s.pending = pairs
                case .stop(let reason):
                    // No word fix here, but the send can still be judged
                    // for habit examples (which allow larger edits).
                    guard HabitExamples.isEnabled() else { return end(s, reason) }
                    s.vocabularyStopped = reason
                    s.pending = []
                    inputSaLog("auto vocabulary: no fix (\(reason)), still watching for the send")
                case .wait:
                    s.pending = []
                }
            }
        }
        schedule(s, after: Self.pollInterval)
    }

    /// Word ranges (in characters) from the system tokenizer.
    static func wordTokens(_ text: String) -> [Range<Int>] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.traditionalChinese)
        tokenizer.string = text
        var result: [Range<Int>] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let low = text.distance(from: text.startIndex, to: range.lowerBound)
            result.append(low..<(low + text[range].count))
            return true
        }
        return result
    }
}
