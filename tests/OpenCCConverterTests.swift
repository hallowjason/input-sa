import Foundation

@main
struct OpenCCConverterTests {
    static func main() throws {
        var failed = 0
        var checks = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failed += 1; print("FAIL: \(label)") }
        }
        let converter = try OpenCCConverter(dictionaryURL: URL(fileURLWithPath: "InputSa/Resources/opencc/s2twp_dict.json"))
        check(converter.convertIfSimplified("测试测试，现在正在看 Whisper 是不是能够顺利载入")
              == "測試測試，現在正在看 Whisper 是不是能夠順利載入", "Simplified polish output becomes Traditional")
        check(converter.convertIfSimplified("请帮我开会") == "請幫我開會", "short Simplified sentences convert")
        for traditional in ["我的手表只要兩百元", "只有一隻貓", "辦道了愿", "這裡的里長", "好的"] {
            check(converter.convertIfSimplified(traditional) == traditional, "Traditional text stays unchanged: \(traditional)")
        }
        print("\(checks - failed)/\(checks) OpenCC conversion checks passed")
        if failed > 0 { exit(1) }
    }
}
