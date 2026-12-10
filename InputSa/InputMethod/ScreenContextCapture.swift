import AppKit
import ApplicationServices
import Carbon

/// Reads a `ScreenContext` from the foreground app when a dictation starts.
///
/// Safety contract:
/// - `begin` runs on the main thread (event-tap path) and does only cheap
///   checks there: switch, exclusion list, accessibility trust (never prompts),
///   secure keyboard entry. Every Accessibility call and every bundle scan
///   happens on a private serial queue, and nothing ever waits for it.
/// - Elements come from the approved app's own AX element, or from the
///   system-wide focus only when its pid is that app or a helper app inside
///   that app's bundle. Text can never come from another app.
/// - A password field (AXSecureTextField) anywhere between the focused element
///   and the element read drops the whole context, and so does any subrole read
///   that fails in an unexpected way. Secure keyboard entry is re-checked
///   before every attempt and after every walk.
/// - Each attempt has a 150 ms budget. Chromium-family apps build their
///   accessibility tree only on request and asynchronously, so for them a few
///   late attempts follow (up to 4.5 s after key-down, only while the
///   dictation is still running); polish uses whatever arrived before it starts.
/// - The log records lengths, AX error codes, standard role names, method
///   names and the bundle id only, never titles or text.
final class ScreenContextCapture {
    static let budget: TimeInterval = 0.15
    /// Separate budget for the optional diagnostics dump, which runs after the
    /// result is stored and never affects it.
    static let diagnosticsBudget: TimeInterval = 0.8
    /// Time for one surrounding-text walk (phase 2). Polish cannot start before
    /// key-up plus recognition; the main thread never waits either way, and the
    /// cursor text from phase 1 is stored before the walk begins.
    static let surroundingBudget: TimeInterval = 0.3
    /// Attempt times after key-down for apps whose tree is built on demand.
    static let attemptOffsets: [TimeInterval] = [0, 0.5, 1.2, 2.8, 4.5]

    /// All AX work and the caches below live on this queue only.
    private static let queue = DispatchQueue(label: "com.inputsa.screen-context", qos: .userInitiated)

    private let lock = NSLock()
    private var captured: ScreenContext?

    /// Context read so far, or nil (not ready, failed, too late).
    var context: ScreenContext? {
        lock.lock(); defer { lock.unlock() }
        return captured
    }

    private func store(_ context: ScreenContext) {
        lock.lock(); captured = context; lock.unlock()
    }

    private func addSurrounding(_ text: String) {
        lock.lock(); captured = captured?.withSurrounding(text); lock.unlock()
    }

    private struct Target {
        let pid: pid_t
        let bundleID: String
        let appName: String?
        let bundleURL: URL?
        let isTerminal: Bool
        let diagnostics: Bool
        let startedAt: Date
    }

    /// The dictation owns the capture; late attempts stop once it is released.
    private final class WeakCapture {
        weak var value: ScreenContextCapture?
        init(_ value: ScreenContextCapture) { self.value = value }
    }

    /// Starts a background read for `app`, or returns nil when nothing may be read.
    static func begin(app: NSRunningApplication?) -> ScreenContextCapture? {
        // Either switch off: put back what an earlier dictation turned on.
        if !ScreenContextPolicy.isEnabled() || !ScreenContextPolicy.chromiumAccessibilityEnabled() {
            queue.async { Activation.restoreAll() }
        }
        guard ScreenContextPolicy.isEnabled() else { return nil }
        guard let app = app, !ScreenContextPolicy.isExcluded(bundleID: app.bundleIdentifier) else {
            inputSaLog("screen context skipped (excluded)")
            return nil
        }
        guard AXIsProcessTrusted() else {
            inputSaLog("screen context skipped (no accessibility permission)")
            return nil
        }
        // Secure keyboard entry is on while any password field (or a terminal's
        // secure entry mode) has focus — never read anything then.
        guard !IsSecureEventInputEnabled() else {
            inputSaLog("screen context skipped (secure input)")
            return nil
        }
        let capture = ScreenContextCapture()
        let bundleID = app.bundleIdentifier ?? ""
        let target = Target(pid: app.processIdentifier, bundleID: bundleID, appName: app.localizedName,
                            bundleURL: app.bundleURL, isTerminal: ScreenContextPolicy.isTerminal(bundleID: bundleID),
                            diagnostics: ScreenContextPolicy.diagnosticsEnabled(), startedAt: Date())
        let allowActivation = ScreenContextPolicy.chromiumAccessibilityEnabled()
        let box = WeakCapture(capture)
        queue.async { attempt(0, target, box, allowActivation: allowActivation) }
        return capture
    }

    // MARK: - Diagnostics probe (only while diagnostics are on)

    /// Distributed notification whose object is a bundle id: runs one capture
    /// attempt on that running app with diagnostics, so its tree can be
    /// examined without a dictation. Does nothing unless screen context and
    /// diagnostics are both on; at most one probe per 3 s; the exclusion list,
    /// accessibility trust and secure input are checked as for a dictation.
    /// What it reads is thrown away; the log gets the usual lengths and shapes.
    static let probeNotification = Notification.Name("com.inputsa.screenContext.probe")
    private static var probeObserver: NSObjectProtocol?
    private static var lastProbe = Date.distantPast

    /// Main thread, once at launch.
    static func installProbeObserver() {
        guard probeObserver == nil else { return }
        probeObserver = DistributedNotificationCenter.default().addObserver(
            forName: probeNotification, object: nil, queue: .main) { note in
            probe(bundleID: note.object as? String)
        }
    }

    private static func probe(bundleID: String?) {
        guard ScreenContextPolicy.isEnabled(), ScreenContextPolicy.diagnosticsEnabled() else { return }
        let now = Date()
        guard now.timeIntervalSince(lastProbe) >= 3 else { return }
        lastProbe = now
        guard let bundleID = bundleID, !bundleID.isEmpty, bundleID.count <= 255,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
            inputSaLog("screen diag probe: skipped (no such running app)")
            return
        }
        guard !ScreenContextPolicy.isExcluded(bundleID: bundleID) else {
            inputSaLog("screen diag probe: skipped (excluded)")
            return
        }
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else {
            inputSaLog("screen diag probe: skipped (no accessibility permission or secure input)")
            return
        }
        let target = Target(pid: app.processIdentifier, bundleID: bundleID, appName: app.localizedName,
                            bundleURL: app.bundleURL, isTerminal: ScreenContextPolicy.isTerminal(bundleID: bundleID),
                            diagnostics: true, startedAt: now)
        inputSaLog("screen diag probe: app=\(bundleID) active=\(app.isActive)")
        queue.async {
            let capture = ScreenContextCapture()
            attempt(0, target, WeakCapture(capture), allowActivation: false)
            withExtendedLifetime(capture) {}
        }
    }

    // MARK: - Attempts (queue only)

    private static func attempt(_ index: Int, _ t: Target, _ box: WeakCapture, allowActivation: Bool) {
        guard let capture = box.value else { return }      // dictation over: stop quietly
        guard !IsSecureEventInputEnabled() else {
            inputSaLog("screen context skipped (secure input)")
            return
        }
        let began = Date()
        let deadline = began.addingTimeInterval(budget)
        var focus = FocusLog()
        let outcome = read(t, deadline: deadline, focus: &focus)
        let ms = Int(Date().timeIntervalSince(began) * 1000)
        let tag = "attempt \(index + 1)/\(attemptOffsets.count)"
        switch outcome {
        case .skipped(let reason):
            inputSaLog("screen context skipped (\(reason), \(tag))")
            return   // nothing is read further, diagnostics included
        case .noFocus(let title, let window):
            let runtime = Activation.runtime(for: t)
            inputSaLog("screen context: app=\(t.bundleID) \(tag) title \(title?.count ?? 0) chars, no focus "
                + "(\(focus.summary)) runtime=\(runtime) (\(ms) ms)")
            if index == 0 {
                capture.store(ScreenContext.make(appName: t.appName, bundleID: t.bundleID, windowTitle: title,
                                                 before: "", after: "", selected: ""))
                if let window = window {
                    collectSurrounding(WalkStart(window: window, anchor: nil, anchorRole: nil), t, into: capture)
                }
            }
            if runtime != .none, index + 1 < attemptOffsets.count {
                // A short dictation releases the capture before the last
                // attempt, so record the first state now as well.
                if index == 0, t.diagnostics { Diagnostics.dump(t) }
                Activation.step(index, runtime: runtime, target: t, allowed: allowActivation)
                let next = t.startedAt.addingTimeInterval(attemptOffsets[index + 1])
                queue.asyncAfter(deadline: .now() + max(0, next.timeIntervalSinceNow)) {
                    attempt(index + 1, t, box, allowActivation: allowActivation)
                }
                return
            }
        case .read(let title, let before, let after, let selected, let note, let walk):
            guard Date() <= deadline else {
                inputSaLog("screen context skipped (timeout, \(ms) ms, \(tag))")
                break
            }
            let context = ScreenContext.make(appName: t.appName, bundleID: t.bundleID, windowTitle: title,
                                             before: before, after: after, selected: selected)
            capture.store(context)
            let empty = context.hasText ? "" : ", empty: \(note)"
            inputSaLog("screen context: app=\(t.bundleID) \(tag) method=\(focus.method) title "
                + "\(context.windowTitle?.count ?? 0) chars, before \(context.textBeforeCursor.count), "
                + "after \(context.textAfterCursor.count), selected \(context.selectedText.count) (\(ms) ms)\(empty)")
            // Phase 2: a terminal that showed its screen needs nothing more.
            if let walk = walk, !(t.isTerminal && context.hasText) {
                collectSurrounding(walk, t, into: capture)
            }
        }
        if t.diagnostics { Diagnostics.dump(t) }
    }

    // MARK: - Accessibility read (queue only)

    private enum Outcome {
        case skipped(String)
        /// No method found the focused element.
        case noFocus(title: String?, window: AXUIElement?)
        /// `note` says why there is no text (empty when there is some).
        /// `walk` is where the surrounding-text walk starts, when there is one.
        case read(title: String?, before: String, after: String, selected: String, note: String, walk: WalkStart?)
    }

    /// Elements handed from the cursor read to the surrounding-text walk.
    private struct WalkStart {
        let window: AXUIElement?
        /// The text input being dictated into; nil when none was found, in
        /// which case the walk reads the visible window from the bottom up.
        let anchor: AXUIElement?
        let anchorRole: String?
    }

    /// Which focus method worked and the error code of each one that did not.
    private struct FocusLog {
        var method = "none"
        var steps: [String] = []
        var summary: String { steps.isEmpty ? "-" : steps.joined(separator: " ") }
    }

    /// UTF-16 units fetched on each side of the cursor: enough for the
    /// character limits even when every character is a surrogate pair.
    private static let beforeUnits = ScreenContext.maxBeforeCursor * 2 + 16
    private static let afterUnits = ScreenContext.maxAfterCursor * 2 + 16
    private static let selectedUnits = ScreenContext.maxSelected * 2 + 16
    /// A terminal screen is mostly padding; fetch enough to survive squeezing it.
    private static let terminalUnits = 8192
    /// Fallback full-value read is refused above this size.
    private static let fullValueLimit = 200_000
    /// Ancestors examined above the focused element.
    private static let maxClimb = 3

    private static func read(_ t: Target, deadline: Date, focus log: inout FocusLog) -> Outcome {
        let appElement = AXUIElementCreateApplication(t.pid)
        let ax = Reader(deadline: deadline)

        // Chromium and Electron start building their accessibility tree when a
        // client asks the application element for its role (their own code:
        // chrome_browser_application_mac.mm, electron_application.mm). The tree
        // is built asynchronously, which is why such apps get late attempts.
        _ = ax.string(appElement, kAXRoleAttribute)

        var title: String?
        let window = ax.element(appElement, kAXFocusedWindowAttribute)
        if let window = window {
            title = ax.string(window, kAXTitleAttribute)
        } else {
            log.steps.append("window=\(ax.lastError.rawValue)")
        }
        // Not finding focus is never final, even when time ran out: the
        // late attempts and activation depend on reaching .noFocus.
        guard let focused = findFocus(t, app: appElement, window: window, ax: ax, log: &log) else {
            return .noFocus(title: title, window: window)
        }
        var walk: WalkStart?
        func nothing(_ note: String) -> Outcome {
            ax.expired ? .skipped("timeout")
                : .read(title: title, before: "", after: "", selected: "", note: note, walk: walk)
        }

        // Climb from the focused element to the first one with readable text.
        // Every element on the way is checked for a password subrole first.
        var element = focused
        var plan = ScreenContextReadPlan.none
        var lastRole: String?
        for level in 0...maxClimb {
            switch secureCheck(element, ax) {
            case .secure: return .skipped("secure field")
            case .unknown(let code): return nothing("subrole error (\(code))")
            case .clear: break
            }
            let role = ax.string(element, kAXRoleAttribute)
            lastRole = role
            let range = ax.selectedRange(element).map { (location: $0.location, length: $0.length) }
            let count = ax.integer(element, kAXNumberOfCharactersAttribute)
            // The whole value is fetched only when it could be used: there is a
            // range, or the terminal rule applies. Never a blind full read.
            let mayUseValue = range != nil || (t.isTerminal && role == (kAXTextAreaRole as String))
            let hasString = count == nil && mayUseValue && ax.hasStringValue(element)
            plan = ScreenContextReadPlan.decide(role: role, range: range, characterCount: count,
                                                hasStringValue: hasString, isTerminal: t.isTerminal)
            if plan != .none { break }
            if let role = role, ScreenContextReadPlan.stopRoles.contains(role) { break }
            guard level < maxClimb, let parent = ax.element(element, kAXParentAttribute) else { break }
            element = parent
        }
        guard !IsSecureEventInputEnabled() else { return .skipped("secure input") }
        let focusedRole = ax.string(focused, kAXRoleAttribute)
        walk = plan == .none
            ? WalkStart(window: window, anchor: focusedRole == "AXWebArea" ? focused : nil, anchorRole: focusedRole)
            : WalkStart(window: window, anchor: element, anchorRole: lastRole)

        switch plan {
        case .none:
            return nothing("no text element (\(ScreenContext.loggableAXName(lastRole)))")
        case .terminalTail:
            if let total = ax.integer(element, kAXNumberOfCharactersAttribute), total > 0,
               let screen = ax.substring(element, location: max(0, total - terminalUnits),
                                         length: min(total, terminalUnits)) {
                return .read(title: title, before: ScreenContext.terminalTail(screen), after: "", selected: "",
                             note: "terminal screen blank", walk: WalkStart(window: window, anchor: nil, anchorRole: nil))
            }
            // Older terminal builds expose only the selection as the value
            // (cmux before its 2026-09-30 accessibility change), so blank here
            // means "not exposed", not "empty screen".
            guard let value = ax.string(element, kAXValueAttribute),
                  (value as NSString).length <= fullValueLimit else { return nothing("terminal text unreadable") }
            return .read(title: title, before: ScreenContext.terminalTail(value), after: "", selected: "",
                         note: "terminal screen not exposed", walk: WalkStart(window: window, anchor: nil, anchorRole: nil))
        case .caret(let rawLocation, let rawLength):
            // Preferred: fetch only the text near the cursor. Any range read that
            // fails falls through to the whole value instead of returning blanks.
            if let total = ax.integer(element, kAXNumberOfCharactersAttribute), total >= 0 {
                let location = min(max(rawLocation, 0), total)
                let length = min(max(rawLength, 0), total - location)
                let beforeStart = max(0, location - beforeUnits)
                let afterStart = location + length
                let before = ax.substring(element, location: beforeStart, length: location - beforeStart)
                let selected = ax.substring(element, location: location, length: min(length, selectedUnits))
                let after = ax.substring(element, location: afterStart, length: min(afterUnits, total - afterStart))
                if let before = before, let selected = selected, let after = after {
                    return .read(title: title, before: before, after: after, selected: selected, note: "field empty",
                                 walk: walk)
                }
            }
            guard let value = ax.string(element, kAXValueAttribute) else { return nothing("text unreadable") }
            guard (value as NSString).length <= fullValueLimit else { return nothing("text too long") }
            let parts = ScreenContext.split(value, selectionLocation: rawLocation, selectionLength: rawLength)
            return .read(title: title, before: parts.before, after: parts.after, selected: parts.selected,
                         note: "field empty", walk: walk)
        }
    }

    /// Methods in order, each logged: the app's own focus; the system-wide
    /// focus (accepted only for this app's pid or one of its bundled helper
    /// apps); each bundled helper app's focus; a bounded search of the focused
    /// window for an element flagged AXFocused. The window search also reads
    /// the role of every web view it passes, which makes Chromium build web
    /// content accessibility when its Sonoma activation feature is enabled
    /// (off by default in Chromium 160; the app-role read covers the rest).
    private static func findFocus(_ t: Target, app: AXUIElement, window: AXUIElement?, ax: Reader,
                                  log: inout FocusLog) -> AXUIElement? {
        if let element = ax.element(app, kAXFocusedUIElementAttribute) {
            log.method = "app"
            return element
        }
        log.steps.append("app=\(ax.lastError.rawValue)")
        // Only web-view hosts (Teams) keep focus in a helper process; other
        // apps' registered helpers are not asked at all.
        let helpers = Activation.runtime(for: t) == .chromiumHelpers ? Activation.helperPIDs(for: t) : []
        let allowed = Set([t.pid] + helpers)

        // The system-wide element must not get a messaging timeout: setting one
        // on it changes the global timeout other code relies on.
        if !ax.expired {
            let systemWide = AXUIElementCreateSystemWide()
            var raw: AnyObject?
            let result = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &raw)
            if result == .success, let raw = raw, CFGetTypeID(raw) == AXUIElementGetTypeID() {
                let element = raw as! AXUIElement
                var pid: pid_t = 0
                if AXUIElementGetPid(element, &pid) == .success, allowed.contains(pid) {
                    log.method = pid == t.pid ? "systemWide" : "systemWide(helper)"
                    return element
                }
                log.steps.append("systemWide=other-app")
            } else {
                log.steps.append("systemWide=\(result.rawValue)")
            }
        }
        for helper in helpers where !ax.expired {
            let helperApp = AXUIElementCreateApplication(helper)
            if let element = ax.element(helperApp, kAXFocusedUIElementAttribute) {
                log.method = "helper"
                return element
            }
            log.steps.append("helper=\(ax.lastError.rawValue)")
        }
        guard let window = window, !ax.expired else { return nil }
        var search = FocusSearch()
        if let element = searchFocused(from: window, ax: ax, search: &search) {
            log.method = "windowSearch"
            log.steps.append("window(nodes \(search.nodes), webArea \(search.webAreas))")
            return element
        }
        log.steps.append("window(nodes \(search.nodes), webArea \(search.webAreas), focused none"
            + "\(search.childErrors.isEmpty ? "" : ", children errors \(search.childErrors.sorted().map(String.init).joined(separator: ","))"))")
        return nil
    }

    private struct FocusSearch {
        var nodes = 0
        var webAreas = 0
        var childErrors = Set<Int32>()
    }

    private static let maxFocusSearchNodes = 150

    /// Breadth-first, so the shallow web view is reached early. Never returns
    /// the window itself or a node with a password (or unreadable) subrole.
    private static func searchFocused(from window: AXUIElement, ax: Reader, search: inout FocusSearch) -> AXUIElement? {
        var queue = ax.children(window, role: nil)
        var head = 0
        while head < queue.count, search.nodes < maxFocusSearchNodes, !ax.expired {
            let element = queue[head]
            head += 1
            search.nodes += 1
            guard let info = ax.nodeInfo(element) else { continue }
            guard case .clear = info.secure else { continue }
            if info.role == "AXWebArea" { search.webAreas += 1 }
            if ScreenContextWalk.kind(role: info.role) == .skip { continue }
            if ax.bool(element, kAXFocusedAttribute) == true { return element }
            let children = ax.children(element, role: info.role)
            if children.isEmpty, ax.lastError != .success { search.childErrors.insert(ax.lastError.rawValue) }
            queue.append(contentsOf: children)
        }
        return nil
    }

    private enum SecureState { case clear, secure, unknown(Int32) }

    /// Fails closed: only "not a password field" and "has no subrole" are clear.
    private static func secureCheck(_ element: AXUIElement, _ ax: Reader) -> SecureState {
        guard ax.bound(element) else { return .unknown(AXError.cannotComplete.rawValue) }
        var value: AnyObject?
        let result = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value)
        switch result {
        case .success:
            return (value as? String) == (kAXSecureTextFieldSubrole as String) ? .secure : .clear
        case .noValue, .attributeUnsupported:
            return .clear
        default:
            return .unknown(result.rawValue)
        }
    }

    // MARK: - Making web content readable (queue only)

    /// Chromium-family apps keep their web content out of the accessibility
    /// tree until a client asks. Steps, each at most once per process:
    /// 1. read the role of every bundled helper app (Chromium's own trigger);
    /// 2. Electron: set AXManualAccessibility (Electron's documented switch,
    ///    no side effects beyond the tree itself);
    /// 3. Chromium browsers and web-view helpers, after step 1–2 attempts
    ///    still found no focus: set AXEnhancedUserInterface. Chromium turns on
    ///    full screen-reader support 2 s later and keeps it until the value is
    ///    set back. Known side effect: window managers (Rectangle and similar)
    ///    move and resize that app's windows slowly while it is on.
    /// Steps 2–3 run only while `ScreenContextPolicy.chromiumAccessibilityKey`
    /// is on; turning it off restores every value Input-sa changed (only ones
    /// it changed: a value already on, e.g. from VoiceOver, is left alone).
    private enum Activation {
        private static var runtimes: [String: ChromiumRuntime] = [:]
        private static var manualSet: Set<pid_t> = []
        private static var enhancedSet: Set<pid_t> = []
        private static var attempted: Set<String> = []

        static func runtime(for t: Target) -> ChromiumRuntime {
            guard let url = t.bundleURL else { return .none }
            return runtime(of: url)
        }

        /// Bundle contents do not change while an app runs; cached by path.
        private static func runtime(of url: URL) -> ChromiumRuntime {
            if let known = runtimes[url.path] { return known }
            let found = ChromiumRuntime.classify(scanFrameworks(url))
            runtimes[url.path] = found
            return found
        }

        /// Running helper apps whose bundle lies inside this app's bundle (by
        /// path, so a look-alike bundle id elsewhere never qualifies) and
        /// itself carries a Chromium framework (Teams' WebView host, not its
        /// renderers, notification or module hosts). Listed afresh every
        /// time: helpers restart, and a cached pid could be reused.
        static func helperPIDs(for t: Target) -> [pid_t] {
            guard let base = t.bundleURL?.standardizedFileURL.path else { return [] }
            let prefix = base.hasSuffix("/") ? base : base + "/"
            return NSWorkspace.shared.runningApplications.compactMap { app -> pid_t? in
                guard app.processIdentifier != t.pid, let url = app.bundleURL?.standardizedFileURL,
                      url.path.hasPrefix(prefix), runtime(of: url) != .none else { return nil }
                return app.processIdentifier
            }
        }

        static func step(_ index: Int, runtime: ChromiumRuntime, target t: Target, allowed: Bool) {
            if index == 0 {
                for helper in (runtime == .chromiumHelpers ? helperPIDs(for: t) : []) {
                    _ = copyRole(AXUIElementCreateApplication(helper))
                }
                if runtime == .electron, allowed, !manualSet.contains(t.pid), once("manual", t.pid) {
                    let code = set(AXUIElementCreateApplication(t.pid), "AXManualAccessibility", true)
                    if code == .success { manualSet.insert(t.pid) }
                    inputSaLog("screen context: activation AXManualAccessibility=\(code.rawValue) app=\(t.bundleID)")
                }
            } else if index == 1, allowed, !manualSet.contains(t.pid) {
                let pids = runtime == .chromiumHelpers ? helperPIDs(for: t) : [t.pid]
                for pid in pids where !enhancedSet.contains(pid) && once("enhanced", pid) {
                    let element = AXUIElementCreateApplication(pid)
                    if copyBool(element, "AXEnhancedUserInterface") == true {
                        inputSaLog("screen context: activation AXEnhancedUserInterface already on app=\(t.bundleID)")
                        continue
                    }
                    let code = set(element, "AXEnhancedUserInterface", true)
                    if code == .success { enhancedSet.insert(pid) }
                    inputSaLog("screen context: activation AXEnhancedUserInterface=\(code.rawValue) "
                        + "app=\(t.bundleID)\(pid == t.pid ? "" : " (helper)")")
                }
            }
        }

        /// Puts back every value Input-sa turned on, for processes still running.
        static func restoreAll() {
            guard !manualSet.isEmpty || !enhancedSet.isEmpty else { return }
            for pid in enhancedSet where NSRunningApplication(processIdentifier: pid) != nil {
                let code = set(AXUIElementCreateApplication(pid), "AXEnhancedUserInterface", false)
                inputSaLog("screen context: restored AXEnhancedUserInterface (\(code.rawValue))")
            }
            for pid in manualSet where NSRunningApplication(processIdentifier: pid) != nil {
                let code = set(AXUIElementCreateApplication(pid), "AXManualAccessibility", false)
                inputSaLog("screen context: restored AXManualAccessibility (\(code.rawValue))")
            }
            manualSet.removeAll()
            enhancedSet.removeAll()
            attempted.removeAll()
        }

        private static func once(_ what: String, _ pid: pid_t) -> Bool {
            attempted.insert("\(what):\(pid)").inserted
        }

        private static func set(_ element: AXUIElement, _ attribute: String, _ value: Bool) -> AXError {
            AXUIElementSetMessagingTimeout(element, 0.3)
            return AXUIElementSetAttributeValue(element, attribute as CFString, (value ? kCFBooleanTrue : kCFBooleanFalse)!)
        }

        private static func copyRole(_ element: AXUIElement) -> AXError {
            AXUIElementSetMessagingTimeout(element, 0.2)
            var value: AnyObject?
            return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
        }

        private static func copyBool(_ element: AXUIElement, _ attribute: String) -> Bool? {
            AXUIElementSetMessagingTimeout(element, 0.2)
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
            return (value as? NSNumber)?.boolValue
        }

        /// Framework directory names (and whether each ships Chromium's pak
        /// resources) from Contents/Frameworks and Contents/Helpers/*.app.
        private static func scanFrameworks(_ bundle: URL) -> [ChromiumRuntime.Framework] {
            let fm = FileManager.default
            func frameworks(in dir: URL, helper: Bool) -> [ChromiumRuntime.Framework] {
                let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
                return names.filter { $0.hasSuffix(".framework") }.map { name in
                    let resources = dir.appendingPathComponent(name).appendingPathComponent("Versions/Current/Resources")
                    let files = (try? fm.contentsOfDirectory(atPath: resources.path)) ?? []
                    return .init(name: name, hasChromiumPak: files.contains { $0.hasSuffix("_100_percent.pak") },
                                 inHelperApp: helper)
                }
            }
            let contents = bundle.appendingPathComponent("Contents")
            var found = frameworks(in: contents.appendingPathComponent("Frameworks"), helper: false)
            let helperDir = contents.appendingPathComponent("Helpers")
            for app in ((try? fm.contentsOfDirectory(atPath: helperDir.path)) ?? []) where app.hasSuffix(".app") {
                found += frameworks(in: helperDir.appendingPathComponent(app)
                    .appendingPathComponent("Contents/Frameworks"), helper: true)
            }
            return found
        }
    }

    // MARK: - Surrounding text (phase 2, queue only)

    /// Node budget for one walk: every node is a round trip served by the
    /// target app's main thread, so this also bounds the load we put on it.
    private static let maxWalkNodes = 300
    private static let maxWalkDepth = 30
    private static let maxWalkLevels = 12

    private struct WalkStats {
        var nodes = 0, hidden = 0, otherColumn = 0, notAbove = 0, secure = 0, unreadable = 0, editable = 0
        var stop = ""
        /// Per level of the sibling walk: "children/own index" (-1 = not listed).
        var levels: [String] = []
        /// Pieces of text collected so far (tells whether a subtree gave any).
        var added = 0
        /// Diagnostics only: visible nodes that gave no text, by role, and the
        /// shapes of the first few (lengths and standard names only).
        var diagnostics = false
        var textless: [String: Int] = [:]
        var samples: [String] = []
        mutating func noteTextless(_ element: AXUIElement, role: String?, children: Int, frame: CGRect?, ax: Reader) {
            guard diagnostics else { return }
            textless[ScreenContext.loggableAXName(role), default: 0] += 1
            guard samples.count < 3 else { return }
            var line = Diagnostics.shape(element, role: role, children: children, ax: ax)
            // An item with no children may still answer a hit test with a
            // deeper element (Qt builds table cells only on demand).
            if samples.isEmpty, let frame = frame { line += " hit: " + Diagnostics.hitShape(element, at: frame, ax: ax) }
            samples.append(line)
        }
    }

    /// Filters for one walk.
    private struct WalkFilter {
        let clip: CGRect?
        /// Text must share the input's column.
        let column: CGRect?
        /// Text must end above the input (positional mode).
        let above: CGRect?
    }

    private static func collectSurrounding(_ start: WalkStart, _ t: Target, into capture: ScreenContextCapture) {
        let began = Date()
        let ax = Reader(deadline: began.addingTimeInterval(surroundingBudget))
        let clip = start.window.flatMap { ax.frame($0) }
        var stats = WalkStats()
        stats.diagnostics = t.diagnostics
        var method: String
        var collector: SurroundingTextCollector
        var inputFrame: CGRect?
        if let anchor = start.anchor, start.anchorRole == "AXWebArea" {
            // Focus is the page itself: its visible text, top-down.
            method = "page"
            collector = SurroundingTextCollector(order: .readingOrder)
            let filter = WalkFilter(clip: clip, column: nil, above: nil)
            for child in ax.children(anchor, role: "AXWebArea") {
                guard visit(child, depth: 1, reverse: false, ax: ax, filter: filter,
                            collector: &collector, stats: &stats) else { break }
            }
        } else if let anchor = start.anchor {
            // Nearest first: the anchor's earlier siblings in reverse, then the
            // parent's earlier siblings, up to the page or window.
            method = "siblings"
            collector = SurroundingTextCollector(order: .nearestFirst)
            let input = ax.frame(anchor)
            inputFrame = input
            let filter = WalkFilter(clip: clip, column: input, above: nil)
            var node = anchor
            levels: for _ in 0..<maxWalkLevels {
                guard let parent = ax.element(node, kAXParentAttribute) else {
                    stats.stop = "no parent (\(ax.lastError.rawValue))"
                    break
                }
                let parentRole = ax.string(parent, kAXRoleAttribute)
                if parentRole == "AXApplication" { break }
                let siblings = ax.children(parent, role: nil)
                let index = siblings.firstIndex(where: { CFEqual($0, node) })
                stats.levels.append("\(siblings.count)/\(index ?? -1)")
                if let index = index {
                    for sibling in siblings[..<index].reversed() {
                        guard visit(sibling, depth: 1, reverse: true, ax: ax, filter: filter,
                                    collector: &collector, stats: &stats) else { break levels }
                    }
                }
                if let role = parentRole, role == "AXWebArea" || role == "AXWindow" { break }
                node = parent
            }
            // Tree order did not lead anywhere (Qt apps such as LINE list the
            // input first, or not at all): fall back to position — text above
            // the input, in its column, nearest kept.
            if collector.text.isEmpty, let window = start.window, input != nil, !ax.expired {
                method = "aboveInput"
                // Its own node budget; the log shows both walks' total.
                let siblingNodes = stats.nodes
                stats.nodes = 0
                defer { stats.nodes += siblingNodes }
                collector = SurroundingTextCollector(order: .readingOrderTail)
                let positional = WalkFilter(clip: clip, column: input, above: input)
                for child in ax.children(window, role: nil) {
                    guard visit(child, depth: 1, reverse: false, ax: ax, filter: positional,
                                collector: &collector, stats: &stats) else { break }
                }
            }
        } else if let window = start.window {
            // No input found: the visible window, bottom part kept.
            method = "window"
            collector = SurroundingTextCollector(order: .readingOrderTail)
            let filter = WalkFilter(clip: clip, column: nil, above: nil)
            for child in ax.children(window, role: nil) {
                guard visit(child, depth: 1, reverse: false, ax: ax, filter: filter,
                            collector: &collector, stats: &stats) else { break }
            }
        } else {
            return
        }
        if stats.stop.isEmpty, ax.expired { stats.stop = "timeout" }
        let ms = Int(Date().timeIntervalSince(began) * 1000)
        // Re-check after the walk: a password field may have taken focus meanwhile.
        guard !IsSecureEventInputEnabled() else {
            inputSaLog("screen context surrounding skipped (secure input)")
            return
        }
        let text = collector.text
        if !text.isEmpty { capture.addSurrounding(text) }
        let levels = stats.levels.isEmpty ? "" : ", levels [\(stats.levels.joined(separator: " "))]"
        inputSaLog("screen context surrounding: \(min(text.count, ScreenContext.maxSurrounding)) chars, method=\(method), "
            + "nodes \(stats.nodes), hidden \(stats.hidden), other column \(stats.otherColumn), "
            + "not above \(stats.notAbove), editable \(stats.editable), secure \(stats.secure), "
            + "unreadable \(stats.unreadable)\(levels) (\(ms) ms\(stats.stop.isEmpty ? "" : ", stop: \(stats.stop)"))")
        if ScreenContextOCR.applies(bundleID: t.bundleID, accessibilityChars: text.count) {
            recognizeAboveInput(t, window: clip, input: inputFrame, into: capture)
        }
        if stats.diagnostics {
            let roles = stats.textless.sorted { $0.value > $1.value }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            inputSaLog("screen diag walk: no text from [\(roles)]"
                + stats.samples.enumerated().map { " | sample \($0.offset + 1): \($0.element)" }.joined())
        }
    }

    /// Visits one node and (for containers) its subtree. Returns false when
    /// the walk must stop (text limit, node limit or time).
    private static func visit(_ element: AXUIElement, depth: Int, reverse: Bool, ax: Reader, filter: WalkFilter,
                              collector: inout SurroundingTextCollector, stats: inout WalkStats) -> Bool {
        guard !collector.isFull else { stats.stop = "text limit"; return false }
        guard stats.nodes < maxWalkNodes else { stats.stop = "node limit"; return false }
        guard !ax.expired else { stats.stop = "timeout"; return false }
        stats.nodes += 1
        // Role, subrole and frame first, in one round trip; the value is read
        // last and only for an approved, non-secure, visible text node.
        guard let info = ax.nodeInfo(element) else { stats.unreadable += 1; return true }
        switch info.secure {
        case .secure: stats.secure += 1; return true
        case .unknown: stats.unreadable += 1; return true
        case .clear: break
        }
        let kind = ScreenContextWalk.kind(role: info.role)
        if kind == .skip { return true }
        if kind == .editable { stats.editable += 1; return true }
        guard ScreenContextWalk.isVisible(info.frame, clip: filter.clip) else { stats.hidden += 1; return true }
        guard ScreenContextWalk.sharesColumn(info.frame, with: filter.column) else { stats.otherColumn += 1; return true }
        switch kind {
        case .text:
            // Containers enclosing the input are entered; only text is placed.
            guard ScreenContextWalk.isAbove(info.frame, input: filter.above) else { stats.notAbove += 1; return true }
            // A text area the user can edit (another form field) is not read.
            if info.role == "AXTextArea", ax.isSettable(element, kAXValueAttribute) != false {
                stats.editable += 1
                return true
            }
            var text = ax.string(element, kAXValueAttribute) ?? ""
            if text.isEmpty, info.role == "AXStaticText" {
                text = ax.string(element, kAXTitleAttribute) ?? ax.string(element, kAXDescriptionAttribute) ?? ""
            }
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                stats.noteTextless(element, role: info.role, children: 0, frame: info.frame, ax: ax)
                return true
            }
            stats.added += 1
            if collector.add(text) { return true }
            stats.stop = "text limit"
            return false
        case .container:
            guard depth < maxWalkDepth else { return true }
            let children = ax.children(element, role: info.role)
            let addedBefore = stats.added
            for child in (reverse ? Array(children.reversed()) : children) {
                guard visit(child, depth: depth + 1, reverse: reverse, ax: ax, filter: filter,
                            collector: &collector, stats: &stats) else { return false }
            }
            // A list or table item whose children gave no text: its own label
            // (value, title, description) is its text. Same filters as text.
            guard stats.added == addedBefore else { return true }
            let isItem = info.role.map(ScreenContextWalk.labelledItemRoles.contains) ?? false
            guard isItem || children.isEmpty else { return true }
            guard ScreenContextWalk.isAbove(info.frame, input: filter.above) else {
                if isItem { stats.notAbove += 1 }
                return true
            }
            var label: String?
            if isItem {
                for attribute in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] where label == nil {
                    label = ScreenContextWalk.itemLabel(role: info.role, value: ax.string(element, attribute),
                                                        title: nil, description: nil)
                }
            }
            guard let text = label else {
                stats.noteTextless(element, role: info.role, children: children.count, frame: info.frame, ax: ax)
                return true
            }
            stats.added += 1
            if collector.add(text) { return true }
            stats.stop = "text limit"
            return false
        case .skip, .editable:
            return true
        }
    }

    // MARK: - Text recognition fallback (allow-listed apps, off by default)

    /// Captures the region above the input in the app's own window and
    /// recognises its text (see `ScreenContextOCR`). Never asks for Screen
    /// Recording: without it this logs one line and returns, so no system
    /// prompt can appear mid-dictation from here. Runs in the background;
    /// a result after the budget, after secure input began, or after the
    /// dictation ended is dropped. The image is never written anywhere.
    private static func recognizeAboveInput(_ t: Target, window: CGRect?, input: CGRect?,
                                            into capture: ScreenContextCapture) {
        guard CGPreflightScreenCaptureAccess() else {
            inputSaLog("screen context ocr skipped (no screen recording permission)")
            return
        }
        guard let window = window, let input = input,
              let crop = ScreenContextOCR.cropRect(window: window, input: input) else {
            inputSaLog("screen context ocr skipped (no input region)")
            return
        }
        guard #available(macOS 14.0, *) else {
            inputSaLog("screen context ocr skipped (needs macOS 14)")
            return
        }
        captureAndRecognize(pid: t.pid, window: window, crop: crop, box: WeakCapture(capture))
    }

    @available(macOS 14.0, *)
    private static func captureAndRecognize(pid: pid_t, window: CGRect, crop: CGRect, box: WeakCapture) {
        let began = Date()
        Task.detached(priority: .userInitiated) {
            func ms() -> Int { Int(Date().timeIntervalSince(began) * 1000) }
            func late() -> Bool { Date().timeIntervalSince(began) > ScreenContextOCR.budget }
            do {
                let image: CGImage
                do {
                    image = try await ScreenContextOCR.capture(pid: pid, windowFrame: window, crop: crop)
                } catch ScreenContextOCR.CaptureError.windowNotFound {
                    inputSaLog("screen context ocr skipped (window not found, \(ms()) ms)")
                    return
                }
                guard !late() else { inputSaLog("screen context ocr skipped (timeout after capture, \(ms()) ms)"); return }
                let lines = try ScreenContextOCR.recognize(image)
                guard !late() else { inputSaLog("screen context ocr skipped (timeout, \(ms()) ms)"); return }
                guard !IsSecureEventInputEnabled() else { inputSaLog("screen context ocr skipped (secure input)"); return }
                let text = ScreenContextOCR.text(from: lines)
                inputSaLog("screen context surrounding: \(text.count) chars, method=ocr, lines \(lines.count) (\(ms()) ms)")
                if !text.isEmpty { box.value?.addSurrounding(text) }
            } catch {
                inputSaLog("screen context ocr failed (\((error as NSError).domain) \((error as NSError).code), \(ms()) ms)")
            }
        }
    }

    // MARK: - Diagnostics (off unless com.inputsa.screenContext.diagnostics is true)

    /// Logs standard role names, attribute names, AX error codes, counts and
    /// lengths. Never text, titles or custom names. Elements with a password
    /// subrole (or an unreadable one) get nothing else read.
    private enum Diagnostics {
        static func dump(_ t: Target) {
            guard !IsSecureEventInputEnabled() else { inputSaLog("screen diag: skipped (secure input)"); return }
            let ax = Reader(deadline: Date().addingTimeInterval(diagnosticsBudget))
            let appElement = AXUIElementCreateApplication(t.pid)
            let appRole = ax.code(appElement, kAXRoleAttribute)
            let window = ax.element(appElement, kAXFocusedWindowAttribute)
            let windowCode = window == nil ? "error \(ax.lastError.rawValue)" : "ok"
            let focused = ax.element(appElement, kAXFocusedUIElementAttribute)
            let focusedCode = focused == nil ? "error \(ax.lastError.rawValue)" : "ok"
            let enhanced = ax.code(appElement, "AXEnhancedUserInterface")
            inputSaLog("screen diag: appRole=\(appRole) focusedWindow=\(windowCode) focused=\(focusedCode) "
                + "enhancedUI=\(enhanced) helpers=\(Activation.helperPIDs(for: t).count) "
                + "runtime=\(Activation.runtime(for: t))")
            if let focused = focused { chain(from: focused, ax: ax) }
            if let window = window { tree(window, ax: ax) }
        }

        private static func chain(from focused: AXUIElement, ax: Reader) {
            var current: AXUIElement? = focused
            var level = 0
            while let element = current, level <= 6, !ax.expired {
                let roleName = ScreenContext.loggableAXName(ax.string(element, kAXRoleAttribute))
                var line = "screen diag [\(level)]: role=\(roleName)"
                switch secureCheck(element, ax) {
                case .secure:
                    inputSaLog(line + " subrole=AXSecureTextField (nothing else read)")
                    return
                case .unknown(let code):
                    inputSaLog(line + " subrole=error \(code) (nothing else read)")
                    return
                case .clear:
                    line += " subrole=" + ScreenContext.loggableAXName(ax.string(element, kAXSubroleAttribute))
                }
                if let range = ax.selectedRange(element) {
                    let location = range.location == NSNotFound ? "notFound" : String(range.location)
                    line += " range=\(location),\(range.length)"
                } else {
                    line += " range=error \(ax.lastError.rawValue)"
                }
                if let count = ax.integer(element, kAXNumberOfCharactersAttribute) {
                    line += " chars=\(count)"
                } else {
                    line += " chars=error \(ax.lastError.rawValue)"
                }
                line += " value=" + ax.valueShape(element)
                line += " settable=" + (ax.isSettable(element, kAXValueAttribute).map { $0 ? "yes" : "no" } ?? "error")
                let names = ax.attributeNames(element)
                line += " attrs=\(names.count)"
                if names.contains("AXSelectedTextMarkerRange") { line += " textMarkers=yes" }
                let parameterized = ax.parameterizedNames(element)
                line += " stringForRange=\(parameterized.contains(kAXStringForRangeParameterizedAttribute as String) ? "yes" : "no")"
                let children = ax.children(element, role: nil)
                line += " children=\(children.isEmpty && ax.lastError != .success ? "error \(ax.lastError.rawValue)" : String(children.count))"
                if level == 0 {
                    line += " names=[\(names.map { ScreenContext.loggableAXName($0) }.joined(separator: ","))]"
                    line += " pnames=[\(parameterized.map { ScreenContext.loggableAXName($0) }.joined(separator: ","))]"
                }
                let parent = ax.element(element, kAXParentAttribute)
                if let parent = parent {
                    let siblings = ax.children(parent, role: nil)
                    let index = siblings.firstIndex(where: { CFEqual($0, element) }) ?? -1
                    line += " parent=ok index=\(index)/\(siblings.count)"
                } else {
                    line += " parent=error \(ax.lastError.rawValue)"
                }
                inputSaLog(line)
                current = parent
                level += 1
            }
        }

        private static let maxTreeNodes = 400
        /// Children expanded per parent in the tree summary: the first 2 and
        /// the last ones (a chat's visible rows are at the end), so one long
        /// list cannot use up the whole node budget.
        private static let maxTreeChildren = 12

        /// Shape of the element the app reports at the centre of `frame`, when
        /// it belongs to the same app and is not the element itself.
        static func hitShape(_ element: AXUIElement, at frame: CGRect, ax: Reader) -> String {
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success, ax.bound(element) else { return "no pid" }
            let app = AXUIElementCreateApplication(pid)
            guard ax.bound(app) else { return "timeout" }
            var hit: AXUIElement?
            let result = AXUIElementCopyElementAtPosition(app, Float(frame.midX), Float(frame.midY), &hit)
            guard result == .success, let found = hit else { return "error \(result.rawValue)" }
            var hitPid: pid_t = 0
            guard AXUIElementGetPid(found, &hitPid) == .success, hitPid == pid else { return "other app" }
            if CFEqual(found, element) { return "same element" }
            guard case .clear = ScreenContextCapture.secureCheck(found, ax) else { return "secure or unreadable" }
            let role = ax.string(found, kAXRoleAttribute)
            return shape(found, role: role, children: ax.children(found, role: role).count, ax: ax)
        }

        /// Shape of one node: role, subrole, child count, the value's type and
        /// length, title/description/help lengths, attribute names. Standard
        /// names and lengths only, never the text.
        static func shape(_ element: AXUIElement, role: String?, children: Int, ax: Reader) -> String {
            func length(_ attribute: String) -> String {
                if let text = ax.string(element, attribute) { return String((text as NSString).length) }
                return ax.lastError == .success ? "nonString" : "error \(ax.lastError.rawValue)"
            }
            func count(_ attribute: String) -> String {
                if let number = ax.integer(element, attribute) { return String(number) }
                if let list = ax.list(element, attribute) { return "list \(list)" }
                return "error \(ax.lastError.rawValue)"
            }
            let subrole = ScreenContext.loggableAXName(ax.string(element, kAXSubroleAttribute))
            let names = ax.attributeNames(element).map { ScreenContext.loggableAXName($0) }
            let parameterized = ax.parameterizedNames(element).map { ScreenContext.loggableAXName($0) }
            return "role=\(ScreenContext.loggableAXName(role)) subrole=\(subrole) children=\(children) "
                + "value=\(ax.valueShape(element)) title=\(length(kAXTitleAttribute)) "
                + "description=\(length(kAXDescriptionAttribute)) help=\(length(kAXHelpAttribute)) "
                + "chars=\(count(kAXNumberOfCharactersAttribute)) selectedText=\(length(kAXSelectedTextAttribute)) "
                + "rows=\(count(kAXRowsAttribute)) columns=\(count(kAXColumnsAttribute)) "
                + "roleDescription=\(length(kAXRoleDescriptionAttribute)) "
                + "attrs=[\(names.joined(separator: ","))] pnames=[\(parameterized.joined(separator: ","))]"
        }

        /// Breadth-first summary of the focused window: nodes per role, depth,
        /// text-bearing nodes and their total length, web areas, the node
        /// flagged AXFocused, and AX error codes. Lengths only.
        private static func tree(_ window: AXUIElement, ax: Reader) {
            var queue: [(AXUIElement, Int)] = [(window, 0)]
            var head = 0
            var roles: [String: Int] = [:]
            var errors: [String: Int] = [:]
            var maxDepth = 0, staticWithText = 0, staticChars = 0, webAreas = 0, secure = 0
            var textAreas = 0, textAreaChars = 0, textAreaSettable = 0
            var focusedAt = "none"
            var trimmed = 0
            var leaves: [String: Int] = [:]
            var samples: [String] = []
            var roleShapes: [String: String] = [:]
            while head < queue.count, head < maxTreeNodes, !ax.expired {
                let (element, depth) = queue[head]
                head += 1
                maxDepth = max(maxDepth, depth)
                guard let info = ax.nodeInfo(element) else {
                    errors["info \(ax.lastError.rawValue)", default: 0] += 1
                    continue
                }
                guard case .clear = info.secure else { secure += 1; continue }
                let role = ScreenContext.loggableAXName(info.role)
                roles[role, default: 0] += 1
                if info.role == "AXWebArea" { webAreas += 1 }
                if depth > 0, focusedAt == "none", ax.bool(element, kAXFocusedAttribute) == true {
                    focusedAt = "\(role)@\(depth)"
                }
                if info.role == "AXStaticText" {
                    let text = ax.string(element, kAXValueAttribute) ?? ax.string(element, kAXTitleAttribute) ?? ""
                    if !text.isEmpty { staticWithText += 1; staticChars += text.count }
                } else if info.role == "AXTextArea" {
                    textAreas += 1
                    if ax.isSettable(element, kAXValueAttribute) == true { textAreaSettable += 1 }
                    if let text = ax.string(element, kAXValueAttribute) { textAreaChars += text.count }
                }
                let children = ax.children(element, role: info.role)
                if children.isEmpty, ax.lastError != .success, ax.lastError != .noValue {
                    errors["children \(ax.lastError.rawValue)", default: 0] += 1
                }
                if children.isEmpty, ScreenContextWalk.kind(role: info.role) == .container {
                    leaves[role, default: 0] += 1
                    if samples.count < 3 { samples.append(shape(element, role: info.role, children: 0, ax: ax)) }
                }
                if let r = info.role, ["AXList", "AXTable", "AXOutline", "AXColumn", "AXGroup", "AXScrollArea"].contains(r),
                   roleShapes[r] == nil {
                    roleShapes[r] = shape(element, role: r, children: children.count, ax: ax)
                }
                let picked = children.count > maxTreeChildren
                    ? Array(children.prefix(2)) + Array(children.suffix(maxTreeChildren - 2)) : children
                trimmed += children.count - picked.count
                queue.append(contentsOf: picked.map { ($0, depth + 1) })
            }
            let roleList = roles.sorted { $0.value > $1.value }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            let errorList = errors.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " ")
            inputSaLog("screen diag tree: nodes \(head)\(head >= maxTreeNodes ? "+" : "")\(ax.expired ? " (timeout)" : ""), "
                + "depth \(maxDepth), webArea \(webAreas), focused \(focusedAt), secure \(secure), "
                + "staticText with text \(staticWithText) (\(staticChars) chars), "
                + "textArea \(textAreas) (settable \(textAreaSettable), \(textAreaChars) chars), "
                + "errors [\(errorList)], roles [\(roleList)], children not expanded \(trimmed)")
            let leafList = leaves.sorted { $0.value > $1.value }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            inputSaLog("screen diag tree leaves: containers without children [\(leafList)]"
                + samples.enumerated().map { " | sample \($0.offset + 1): \($0.element)" }.joined())
            for (role, line) in roleShapes.sorted(by: { $0.key < $1.key }) {
                inputSaLog("screen diag tree first \(role): \(line)")
            }
        }
    }

    /// Every AX call goes through here: before each one the element's
    /// messaging timeout is cut to the time left, so the whole read — not just
    /// its result — stays inside the budget. Per-element, so the system-wide
    /// timeout other code relies on is left alone.
    private final class Reader {
        let deadline: Date
        /// Error of the most recent call (success after a successful one).
        private(set) var lastError: AXError = .success

        init(deadline: Date) { self.deadline = deadline }

        var expired: Bool { deadline.timeIntervalSinceNow <= 0.005 }

        func bound(_ element: AXUIElement) -> Bool {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.005 else { lastError = .cannotComplete; return false }
            AXUIElementSetMessagingTimeout(element, Float(remaining))
            return true
        }

        private func copy(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
            guard bound(element) else { return nil }
            var value: AnyObject?
            let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
            lastError = result
            guard result == .success else { return nil }
            return value
        }

        func code(_ element: AXUIElement, _ attribute: String) -> String {
            copy(element, attribute) == nil ? "error \(lastError.rawValue)" : "ok"
        }

        func element(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
            guard let raw = copy(parent, attribute) else { return nil }
            guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { lastError = .illegalArgument; return nil }
            return (raw as! AXUIElement)
        }

        func string(_ element: AXUIElement, _ attribute: String) -> String? {
            copy(element, attribute) as? String
        }

        func integer(_ element: AXUIElement, _ attribute: String) -> Int? {
            (copy(element, attribute) as? NSNumber)?.intValue
        }

        func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
            (copy(element, attribute) as? NSNumber)?.boolValue
        }

        /// Number of entries when the attribute is an array.
        func list(_ element: AXUIElement, _ attribute: String) -> Int? {
            (copy(element, attribute) as? [AnyObject])?.count
        }

        func hasStringValue(_ element: AXUIElement) -> Bool {
            copy(element, kAXValueAttribute) is String
        }

        /// "String len N", another type's name, or the error — never the value.
        func valueShape(_ element: AXUIElement) -> String {
            guard let value = copy(element, kAXValueAttribute) else { return "error \(lastError.rawValue)" }
            if let text = value as? String { return "String len \((text as NSString).length)" }
            if value is NSNumber { return "Number" }
            return "type \(CFGetTypeID(value))"
        }

        func attributeNames(_ element: AXUIElement) -> [String] {
            guard bound(element) else { return [] }
            var names: CFArray?
            guard AXUIElementCopyAttributeNames(element, &names) == .success else { return [] }
            return (names as? [String]) ?? []
        }

        func parameterizedNames(_ element: AXUIElement) -> [String] {
            guard bound(element) else { return [] }
            var names: CFArray?
            guard AXUIElementCopyParameterizedAttributeNames(element, &names) == .success else { return [] }
            return (names as? [String]) ?? []
        }

        struct NodeInfo {
            let role: String?
            let secure: SecureState
            let frame: CGRect?
        }

        /// Role, subrole, position and size in one round trip. A subrole slot
        /// that is neither a string nor an explicit "no value"/"unsupported"
        /// marks the node as unknown, which the walk treats as unreadable.
        func nodeInfo(_ element: AXUIElement) -> NodeInfo? {
            guard bound(element) else { return nil }
            let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
            var values: CFArray?
            let result = AXUIElementCopyMultipleAttributeValues(element, names, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
            lastError = result
            guard result == .success, let slots = values as? [AnyObject], slots.count == 4 else {
                return nil
            }
            let role = slots[0] as? String
            let secure: SecureState
            if let subrole = slots[1] as? String {
                secure = subrole == (kAXSecureTextFieldSubrole as String) ? .secure : .clear
            } else if let error = Self.axError(slots[1]) {
                secure = (error == .noValue || error == .attributeUnsupported) ? .clear : .unknown(error.rawValue)
            } else {
                // Unexpected slot encoding: ask for the subrole alone, which is
                // the path already proven on real apps. Still fails closed.
                secure = ScreenContextCapture.secureCheck(element, self)
            }
            var frame: CGRect?
            if let origin = Self.point(slots[2]), let size = Self.size(slots[3]) {
                frame = CGRect(origin: origin, size: size)
            }
            return NodeInfo(role: role, secure: secure, frame: frame)
        }

        func frame(_ element: AXUIElement) -> CGRect? {
            guard let origin = copy(element, kAXPositionAttribute).flatMap(Self.point),
                  let size = copy(element, kAXSizeAttribute).flatMap(Self.size) else { return nil }
            return CGRect(origin: origin, size: size)
        }

        /// Lists and tables offer only their on-screen rows when asked.
        /// `lastError` tells an empty list from a failed read afterwards.
        func children(_ element: AXUIElement, role: String?) -> [AXUIElement] {
            var attributes = [kAXChildrenAttribute]
            if let role = role {
                if role == "AXTable" || role == "AXOutline" { attributes.insert(kAXVisibleRowsAttribute, at: 0) }
                if role == "AXList" { attributes.insert(kAXVisibleChildrenAttribute, at: 0) }
            }
            for attribute in attributes {
                if let raw = copy(element, attribute) as? [AnyObject],
                   !raw.isEmpty || attribute == kAXChildrenAttribute {
                    return raw.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
                }
            }
            return []
        }

        /// nil when it cannot be determined (treated as editable by the caller).
        func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool? {
            guard bound(element) else { return nil }
            var settable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success else { return nil }
            return settable.boolValue
        }

        private static func axError(_ slot: AnyObject) -> AXError? {
            guard CFGetTypeID(slot) == AXValueGetTypeID(), AXValueGetType(slot as! AXValue) == .axError else { return nil }
            var error = AXError.success
            guard AXValueGetValue(slot as! AXValue, .axError, &error) else { return nil }
            return error
        }

        private static func point(_ slot: AnyObject) -> CGPoint? {
            guard CFGetTypeID(slot) == AXValueGetTypeID(), AXValueGetType(slot as! AXValue) == .cgPoint else { return nil }
            var value = CGPoint.zero
            return AXValueGetValue(slot as! AXValue, .cgPoint, &value) ? value : nil
        }

        private static func size(_ slot: AnyObject) -> CGSize? {
            guard CFGetTypeID(slot) == AXValueGetTypeID(), AXValueGetType(slot as! AXValue) == .cgSize else { return nil }
            var value = CGSize.zero
            return AXValueGetValue(slot as! AXValue, .cgSize, &value) ? value : nil
        }

        func selectedRange(_ element: AXUIElement) -> CFRange? {
            guard let raw = copy(element, kAXSelectedTextRangeAttribute) else { return nil }
            guard CFGetTypeID(raw) == AXValueGetTypeID() else { lastError = .illegalArgument; return nil }
            var range = CFRange()
            guard AXValueGetValue(raw as! AXValue, .cfRange, &range) else { lastError = .illegalArgument; return nil }
            return range
        }

        func substring(_ element: AXUIElement, location: Int, length: Int) -> String? {
            guard length >= 0 else { return nil }
            if length == 0 { return "" }
            guard bound(element) else { return nil }
            var cfRange = CFRange(location: location, length: length)
            guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else { return nil }
            var value: AnyObject?
            let result = AXUIElementCopyParameterizedAttributeValue(
                element, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &value)
            lastError = result
            guard result == .success else { return nil }
            return value as? String
        }
    }
}
