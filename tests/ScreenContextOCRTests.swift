import Foundation
import CoreGraphics
import CoreText

// Synthetic data only: the recognition check draws its own image.

var passed = 0
var failed = 0

func check(_ label: String, _ cond: Bool) {
    if cond { passed += 1; print("  PASS: \(label)") }
    else    { failed += 1; print("  FAIL: \(label)") }
}

/// White image with black text lines, drawn with Core Text.
func render(_ lines: [String], width: Int = 900, lineHeight: Int = 70) -> CGImage? {
    let height = lineHeight * (lines.count + 1)
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateWithName("PingFang TC" as CFString, 36, nil)
    for (index, line) in lines.enumerated() {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
        ]
        let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: attributes))
        context.textPosition = CGPoint(x: 30, y: height - lineHeight * (index + 1))
        CTLineDraw(ctLine, context)
    }
    return context.makeImage()
}

@main
enum ScreenContextOCRTests {
    static func main() {
        typealias O = ScreenContextOCR

        // Region: the input's column, from the window top to the input top.
        let window = CGRect(x: 1873, y: 85, width: 1430, height: 859)
        let input = CGRect(x: 2200, y: 820, width: 1090, height: 100)
        check("crop is window-local, input column, above the input",
              O.cropRect(window: window, input: input) == CGRect(x: 327, y: 0, width: 1090, height: 735))
        check("input wider than window is clipped",
              O.cropRect(window: window, input: CGRect(x: 1800, y: 820, width: 2000, height: 80))
                == CGRect(x: 0, y: 0, width: 1430, height: 735))
        check("input at the very top gives nothing",
              O.cropRect(window: window, input: CGRect(x: 2200, y: 100, width: 500, height: 40)) == nil)
        check("input outside the window gives nothing",
              O.cropRect(window: window, input: CGRect(x: 100, y: 820, width: 300, height: 40)) == nil)
        check("frames match within 2 points", O.framesMatch(window, window.offsetBy(dx: 1, dy: -1))
              && !O.framesMatch(window, window.offsetBy(dx: 5, dy: 0)))

        // Who gets it
        let defaults = UserDefaults(suiteName: "ocr-tests-\(UUID().uuidString)")!
        check("off by default", !O.isEnabled(defaults)
              && !O.applies(bundleID: "jp.naver.line.mac", accessibilityChars: 0, defaults: defaults))
        defaults.set(true, forKey: O.enabledKey)
        check("LINE with no accessibility text", O.applies(bundleID: "jp.naver.line.mac", accessibilityChars: 0, defaults: defaults))
        check("not when accessibility found text",
              !O.applies(bundleID: "jp.naver.line.mac", accessibilityChars: 12, defaults: defaults))
        check("other apps never",
              !O.applies(bundleID: "com.google.Chrome", accessibilityChars: 0, defaults: defaults)
              && !O.applies(bundleID: nil, accessibilityChars: 0, defaults: defaults)
              && !O.applies(bundleID: "", accessibilityChars: 0, defaults: defaults))
        defaults.set(["com.example.chat"], forKey: O.appsKey)
        check("allow list can be changed", O.applies(bundleID: "com.example.chat", accessibilityChars: 0, defaults: defaults)
              && !O.applies(bundleID: "jp.naver.line.mac", accessibilityChars: 0, defaults: defaults))

        // Lines to text
        let lines = [
            O.Line(text: "下午 3:05", box: CGRect(x: 0.8, y: 0.5, width: 0.1, height: 0.04)),
            O.Line(text: "最新一則", box: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.05)),
            O.Line(text: "最舊一則", box: CGRect(x: 0.1, y: 0.8, width: 0.3, height: 0.05)),
            O.Line(text: "右邊", box: CGRect(x: 0.6, y: 0.5, width: 0.1, height: 0.05)),
            O.Line(text: "左邊", box: CGRect(x: 0.1, y: 0.5, width: 0.1, height: 0.05)),
            O.Line(text: "  ", box: CGRect(x: 0.1, y: 0.3, width: 0.1, height: 0.05)),
        ]
        check("top to bottom, left to right, times and blanks dropped",
              O.text(from: lines) == "最舊一則\n左邊\n右邊\n最新一則")
        check("keeps the bottom within the limit", O.text(from: lines, limit: 6) == "最新一則")

        // Recognition on a synthetic Traditional Chinese image
        let sample = ["明天下午三點在佛堂集合", "請大家記得帶餐具", "GitHub 上的檔案已更新"]
        guard let image = render(sample) else { check("render synthetic image", false); return finish() }
        let began = Date()
        let recognized = (try? O.recognize(image)) ?? []
        let ms = Int(Date().timeIntervalSince(began) * 1000)
        let text = O.text(from: recognized)
        print("  recognition: \(recognized.count) lines, \(text.count) chars, \(ms) ms")
        check("recognizes Traditional Chinese lines", text.contains("佛堂集合") && text.contains("餐具"))
        check("recognizes mixed English", text.contains("GitHub"))
        check("keeps line order", (text.range(of: "佛堂")?.lowerBound ?? text.endIndex) < (text.range(of: "餐具")?.lowerBound ?? text.startIndex))
        finish()
    }

    static func finish() {
        print("\n\(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
