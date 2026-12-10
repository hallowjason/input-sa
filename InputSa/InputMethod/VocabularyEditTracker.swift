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
        init(element: AXUIElement, pid: pid_t, injected: String) {
            self.element = element
            self.pid = pid
            self.injected = injected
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
    func start(element: AXUIElement?, pid: pid_t?, bundleID: String?, injected: String) {
        stop("replaced")
        guard Self.isEnabled() else { return }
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
        let session = Session(element: element, pid: pid, injected: injected)
        queue.async {
            self.session = session
            self.schedule(session, after: Self.firstReadDelay)
        }
    }

    /// Any thread. Ends tracking without saving (next dictation, shutdown).
    func stop(_ reason: String) {
        queue.async { if let s = self.session { self.end(s, reason) } }
    }

    // MARK: - Queue only

    /// `keep`: the user finished with the field normally (sent, left, time
    /// up), so the last settled fix is saved. Otherwise it is dropped.
    private func end(_ s: Session, _ reason: String, keep: Bool = false, pairs: [VocabularyLearning.Pair]? = nil) {
        guard session === s else { return }
        session = nil
        let learned = keep ? (pairs ?? s.pending) : []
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

        let app = AXUIElementCreateApplication(s.pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        AXUIElementSetMessagingTimeout(s.element, 0.25)
        var raw: AnyObject?
        let focusResult = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &raw)
        guard focusResult == .success, let focused = raw, CFGetTypeID(focused) == AXUIElementGetTypeID(),
              CFEqual(focused, s.element) else {
            return end(s, focusResult == .success ? "focus left the field" : "focus unreadable (\(focusResult.rawValue))",
                       keep: true)
        }
        var subrole: AnyObject?
        let subroleResult = AXUIElementCopyAttributeValue(s.element, kAXSubroleAttribute as CFString, &subrole)
        switch subroleResult {
        case .success where (subrole as? String) == (kAXSecureTextFieldSubrole as String):
            return end(s, "password field")
        case .success, .noValue, .attributeUnsupported:
            break
        default:
            return end(s, "subrole unreadable (\(subroleResult.rawValue))")
        }
        var value: AnyObject?
        let valueResult = AXUIElementCopyAttributeValue(s.element, kAXValueAttribute as CFString, &value)
        guard valueResult == .success, let text = value as? String else {
            return end(s, "value unreadable (\(valueResult.rawValue))", keep: true)
        }
        guard (text as NSString).length <= Self.maxFieldUnits else { return end(s, "field too long") }

        guard let baseline = s.baseline else {
            if text.contains(s.injected) {
                s.baseline = text
                s.last = text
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
            guard let final = s.last, !final.allSatisfy({ $0.isWhitespace }), final != baseline else {
                return end(s, "field cleared or sent")
            }
            if case .learned(let pairs) = VocabularyLearning.evaluate(injected: s.injected, baseline: baseline,
                                                                       current: final, tokens: Self.wordTokens) {
                return end(s, "field cleared or sent", keep: true, pairs: pairs)
            }
            return end(s, "field cleared or sent")
        }
        if text == s.last {
            s.unchanged += 1
        } else {
            s.unchanged = 0
            s.last = text
        }
        if s.unchanged >= Self.settledPolls, s.judged != text {
            s.judged = text
            if text == baseline {
                s.pending = []   // the edit was undone
            } else {
                switch VocabularyLearning.evaluate(injected: s.injected, baseline: baseline, current: text,
                                                   tokens: Self.wordTokens) {
                case .learned(let pairs):
                    s.pending = pairs
                case .stop(let reason):
                    return end(s, reason)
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
