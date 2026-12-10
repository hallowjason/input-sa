import Foundation
import CoreGraphics
import Vision
import ScreenCaptureKit

/// Text recognition of the conversation above the input, for allow-listed
/// apps whose accessibility tree gives no text (LINE draws its messages
/// itself). Off by default; the user turns it on and grants Screen Recording
/// in Preferences. The capture itself lives in ScreenContextCapture.
///
/// - Only apps on the allow list (default: LINE), and only when the
///   accessibility walk found no text at all.
/// - Only the app's own window, cropped to the input's column from the top of
///   the window down to the input, so a contact list beside it stays out.
/// - Recognition is Apple Vision on this Mac (Traditional Chinese, English);
///   nothing goes over the network. The image stays in memory and is never
///   written or logged.
/// - Recognised text goes through the normal screen-text channel (1,500
///   characters, the same prompt block, never to the Mac mini backup).
enum ScreenContextOCR {
    /// Unset means off.
    static let enabledKey = "com.inputsa.screenContext.ocr"
    /// Bundle ids that may be recognised; unset means `defaultApps`.
    static let appsKey = "com.inputsa.screenContext.ocrApps"
    static let defaultApps = ["jp.naver.line.mac"]
    /// Whole capture plus recognition; a later result is thrown away.
    static let budget: TimeInterval = 2.0
    /// Narrower or shorter regions are not worth recognising.
    static let minimumSide: CGFloat = 40

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    static func apps(_ defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: appsKey) ?? defaultApps
    }

    /// True only for an allow-listed app whose accessibility walk gave no text.
    static func applies(bundleID: String?, accessibilityChars: Int, defaults: UserDefaults = .standard) -> Bool {
        guard isEnabled(defaults), accessibilityChars == 0, let bundleID = bundleID, !bundleID.isEmpty else { return false }
        return apps(defaults).contains(bundleID)
    }

    /// The part of the window to read, in window-local points: the input's
    /// horizontal span, from the window's top edge to the input's top edge.
    /// Both frames are global, top-left origin (accessibility and window
    /// server agree). nil when the region is too small or the input is not
    /// inside the window.
    static func cropRect(window: CGRect, input: CGRect) -> CGRect? {
        let left = max(input.minX, window.minX), right = min(input.maxX, window.maxX)
        let top = window.minY, bottom = min(input.minY, window.maxY)
        guard right - left >= minimumSide, bottom - top >= minimumSide else { return nil }
        return CGRect(x: left - window.minX, y: top - window.minY, width: right - left, height: bottom - top)
    }

    /// Same window: frames within 2 points of each other.
    static func framesMatch(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2
            && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }

    struct Line: Equatable {
        let text: String
        /// Vision's normalized box (origin bottom-left).
        let box: CGRect
    }

    /// Lines top to bottom (left to right on the same row), bare times and
    /// dates dropped, blanks dropped, the bottom part kept within the screen
    /// text limit.
    static func text(from lines: [Line], limit: Int = ScreenContext.maxSurrounding) -> String {
        let ordered = lines.sorted {
            abs($0.box.midY - $1.box.midY) > min($0.box.height, $1.box.height) / 2
                ? $0.box.midY > $1.box.midY : $0.box.minX < $1.box.minX
        }
        var collector = SurroundingTextCollector(order: .readingOrderTail, limit: limit)
        for line in ordered {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !ScreenContextWalk.isTimeOrDate(text) else { continue }
            collector.add(text)
        }
        return collector.text
    }

    enum CaptureError: Error { case windowNotFound }

    /// Captures `crop` (window-local points) of the app's window whose frame
    /// matches `windowFrame`. Requires Screen Recording; callers check
    /// `CGPreflightScreenCaptureAccess()` first so this never prompts.
    @available(macOS 14.0, *)
    static func capture(pid: pid_t, windowFrame: CGRect, crop: CGRect) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard let window = content.windows.first(where: {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0 && framesMatch($0.frame, windowFrame)
        }) else { throw CaptureError.windowNotFound }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.sourceRect = crop
        configuration.width = Int(crop.width * scale)
        configuration.height = Int(crop.height * scale)
        configuration.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    /// Apple Vision text recognition, on the calling thread.
    static func recognize(_ image: CGImage) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { Line(text: $0.string, box: observation.boundingBox) }
        }
    }
}
