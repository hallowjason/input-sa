import AppKit
import ApplicationServices
import Carbon

/// Reads a `ScreenContext` from the foreground app when a dictation starts.
///
/// Safety contract:
/// - `begin` runs on the main thread (event-tap path) and does only cheap
///   checks there: switch, exclusion list, accessibility trust (never prompts),
///   secure keyboard entry. Every Accessibility call happens on a background
///   queue, and nothing ever waits for it.
/// - Reads go through the foreground app's own AX element (not the
///   system-wide one), so the text cannot come from a different app than the
///   one the exclusion list approved, even if focus changes meanwhile.
/// - A password field (AXSecureTextField) drops the whole context. Cursor text
///   is read only from text-input roles.
/// - The whole read has a 150 ms budget; a late or failed read is discarded and
///   the dictation simply has no context.
/// - The log records lengths and the bundle id only, never titles or text.
final class ScreenContextCapture {
    static let budget: TimeInterval = 0.15

    private let lock = NSLock()
    private var captured: ScreenContext?

    /// Context read within the budget, or nil (not ready, failed, too late).
    var context: ScreenContext? {
        lock.lock(); defer { lock.unlock() }
        return captured
    }

    private func store(_ context: ScreenContext) {
        lock.lock(); captured = context; lock.unlock()
    }

    /// Starts a background read for `app`, or returns nil when nothing may be read.
    static func begin(app: NSRunningApplication?) -> ScreenContextCapture? {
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
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier ?? ""
        let appName = app.localizedName
        let deadline = Date().addingTimeInterval(budget)
        DispatchQueue.global(qos: .userInitiated).async {
            let began = Date()
            let outcome = read(pid: pid, deadline: deadline)
            let ms = Int(Date().timeIntervalSince(began) * 1000)
            switch outcome {
            case .skipped(let reason):
                inputSaLog("screen context skipped (\(reason))")
            case .read(let title, let before, let after, let selected):
                guard Date() <= deadline else {
                    inputSaLog("screen context skipped (timeout, \(ms) ms)")
                    return
                }
                let context = ScreenContext.make(appName: appName, bundleID: bundleID, windowTitle: title,
                                                 before: before, after: after, selected: selected)
                capture.store(context)
                inputSaLog("screen context: app=\(bundleID) title \(context.windowTitle?.count ?? 0) chars, "
                    + "before \(context.textBeforeCursor.count), after \(context.textAfterCursor.count), "
                    + "selected \(context.selectedText.count) (\(ms) ms)")
            }
        }
        return capture
    }

    // MARK: - Accessibility read (background queue only)

    private enum Outcome {
        case skipped(String)
        case read(title: String?, before: String, after: String, selected: String)
    }

    /// UTF-16 units fetched on each side of the cursor: enough for the
    /// character limits even when every character is a surrogate pair.
    private static let beforeUnits = ScreenContext.maxBeforeCursor * 2 + 16
    private static let afterUnits = ScreenContext.maxAfterCursor * 2 + 16
    private static let selectedUnits = ScreenContext.maxSelected * 2 + 16
    /// Fallback full-value read is refused above this size.
    private static let fullValueLimit = 200_000

    private static let textRoles: Set<String> = [
        kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String,
    ]

    private static func read(pid: pid_t, deadline: Date) -> Outcome {
        let appElement = AXUIElementCreateApplication(pid)
        let ax = Reader(deadline: deadline)

        var title: String?
        if let window = ax.element(appElement, kAXFocusedWindowAttribute) {
            title = ax.string(window, kAXTitleAttribute)
        }
        guard let focused = ax.element(appElement, kAXFocusedUIElementAttribute) else {
            return ax.expired ? .skipped("timeout") : .read(title: title, before: "", after: "", selected: "")
        }
        let nothing = Outcome.read(title: title, before: "", after: "", selected: "")

        // Subrole first, failing closed: only "has no subrole" counts as safe.
        guard ax.bound(focused) else { return .skipped("timeout") }
        var subroleValue: AnyObject?
        switch AXUIElementCopyAttributeValue(focused, kAXSubroleAttribute as CFString, &subroleValue) {
        case .success:
            if (subroleValue as? String) == (kAXSecureTextFieldSubrole as String) { return .skipped("secure field") }
        case .noValue, .attributeUnsupported:
            break
        default:
            return nothing
        }
        guard !IsSecureEventInputEnabled() else { return .skipped("secure input") }
        guard let role = ax.string(focused, kAXRoleAttribute), textRoles.contains(role),
              let range = ax.selectedRange(focused) else { return nothing }

        // Preferred: fetch only the text near the cursor.
        if let total = ax.integer(focused, kAXNumberOfCharactersAttribute), total >= 0 {
            let location = min(max(range.location, 0), total)
            let length = min(max(range.length, 0), total - location)
            let beforeStart = max(0, location - beforeUnits)
            let afterStart = location + length
            if let before = ax.substring(focused, location: beforeStart, length: location - beforeStart) {
                let selected = length > 0
                    ? (ax.substring(focused, location: location, length: min(length, selectedUnits)) ?? "") : ""
                let after = afterStart < total
                    ? (ax.substring(focused, location: afterStart, length: min(afterUnits, total - afterStart)) ?? "") : ""
                return .read(title: title, before: before, after: after, selected: selected)
            }
        }
        // Fallback: the whole value, only when it is reasonably small.
        guard let value = ax.string(focused, kAXValueAttribute),
              (value as NSString).length <= fullValueLimit else { return nothing }
        let parts = ScreenContext.split(value, selectionLocation: range.location, selectionLength: range.length)
        return .read(title: title, before: parts.before, after: parts.after, selected: parts.selected)
    }

    /// Every AX call goes through here: before each one the element's
    /// messaging timeout is cut to the time left, so the whole read — not just
    /// its result — stays inside the budget. Per-element, so the system-wide
    /// timeout other code relies on is left alone.
    private struct Reader {
        let deadline: Date

        var expired: Bool { deadline.timeIntervalSinceNow <= 0.005 }

        func bound(_ element: AXUIElement) -> Bool {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.005 else { return false }
            AXUIElementSetMessagingTimeout(element, Float(remaining))
            return true
        }

        func element(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
            guard bound(parent) else { return nil }
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(parent, attribute as CFString, &value) == .success,
                  let raw = value, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            return (raw as! AXUIElement)
        }

        func string(_ element: AXUIElement, _ attribute: String) -> String? {
            guard bound(element) else { return nil }
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
            return value as? String
        }

        func integer(_ element: AXUIElement, _ attribute: String) -> Int? {
            guard bound(element) else { return nil }
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
            return (value as? NSNumber)?.intValue
        }

        func selectedRange(_ element: AXUIElement) -> CFRange? {
            guard bound(element) else { return nil }
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
                  let raw = value, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var range = CFRange()
            guard AXValueGetValue(raw as! AXValue, .cfRange, &range) else { return nil }
            return range
        }

        func substring(_ element: AXUIElement, location: Int, length: Int) -> String? {
            guard length >= 0 else { return nil }
            if length == 0 { return "" }
            guard bound(element) else { return nil }
            var cfRange = CFRange(location: location, length: length)
            guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else { return nil }
            var value: AnyObject?
            guard AXUIElementCopyParameterizedAttributeValue(
                element, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &value) == .success
            else { return nil }
            return value as? String
        }
    }
}
