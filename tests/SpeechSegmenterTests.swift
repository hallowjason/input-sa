import Foundation

@main
struct SpeechSegmenterTests {
    static func main() {
        var failed = 0
        var checks = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failed += 1; print("FAIL: \(label)") }
        }
        // Synthetic audio: "speech" is a loud square wave, a pause is near-silence.
        func pcm(_ parts: [(seconds: Double, loud: Bool)]) -> Data {
            var data = Data()
            for part in parts {
                let n = Int(part.seconds * 16_000)
                for i in 0..<n {
                    let value: Int16 = part.loud ? (i % 40 < 20 ? 9_000 : -9_000) : Int16(i % 7 - 3)
                    withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
                }
            }
            return data
        }
        func seconds(_ bytes: Int?) -> Double? { bytes.map { Double($0) / 32_000 } }

        check(SpeechSegmenter.nextCut(in: pcm([(5, true), (1, false), (1, true)])) == nil,
              "a pause before 6 s does not cut")
        let paused = seconds(SpeechSegmenter.nextCut(in: pcm([(8, true), (1, false), (2, true)])))
        check(paused.map { abs($0 - 8.3) < 0.05 } == true, "a pause after 6 s cuts in the middle of the pause (\(paused ?? -1))")
        check(SpeechSegmenter.nextCut(in: pcm([(8, true), (0.4, false), (2, true)])) == nil,
              "a short breath is not a pause")
        let straddle = seconds(SpeechSegmenter.nextCut(in: pcm([(5.8, true), (1, false), (1, true)])))
        check(straddle.map { $0 >= 6 && $0 <= 6.8 } == true, "a pause across the 6 s mark cuts inside it (\(straddle ?? -1))")
        let ongoing = seconds(SpeechSegmenter.nextCut(in: pcm([(7, true), (0.7, false)])))
        check(ongoing.map { abs($0 - 7.3) < 0.05 } == true, "a pause still going at the end can cut")
        check(SpeechSegmenter.nextCut(in: pcm([(20, true)])) == nil, "continuous speech keeps growing before 25 s")
        let forced = seconds(SpeechSegmenter.nextCut(in: pcm([(26, true)])))
        check(forced.map { $0 >= 22 && $0 <= 25 } == true, "continuous speech is cut by 25 s (\(forced ?? -1))")
        check(SpeechSegmenter.nextCut(in: Data()) == nil, "empty audio does not cut")
        check((SpeechSegmenter.nextCut(in: pcm([(8, true), (1, false), (2, true)])) ?? 1) % 2 == 0,
              "cuts land on a sample boundary")

        check(SpeechSegmenter.isSilent(pcm([(6, false)])), "a pause to think is silent")
        check(!SpeechSegmenter.isSilent(pcm([(5, false), (0.2, true)])), "a moment of speech is not silent")
        check(SpeechSegmenter.isSilent(Data()), "no audio is silent")
        check(SpeechSegmenter.isInventedLine("Thank you."), "a lone Thank you is an invented line")
        check(SpeechSegmenter.isInventedLine(" 謝謝觀看！"), "謝謝觀看 is an invented line")
        check(SpeechSegmenter.isInventedLine("字幕由 Amara.org 社群提供"), "a subtitle credit is an invented line")
        check(!SpeechSegmenter.isInventedLine("Thank you 這句要留著"), "Thank you inside a sentence stays")
        check(!SpeechSegmenter.isInventedLine("謝謝大家"), "謝謝大家 is something people say")
        check(!SpeechSegmenter.isInventedLine("自由書寫都好"), "ordinary speech stays")
        check(SegmentText.join(["今天開會，", "明天出貨。"]) == "今天開會，明天出貨。", "Chinese pieces join without spaces")
        check(SegmentText.join(["我們用 Claude", "Code 整理"]) == "我們用 Claude Code 整理", "Latin words keep one space")
        check(SegmentText.join(["版本 2", "3 號"]) == "版本 2 3 號", "numbers stay apart")
        check(SegmentText.join(["所以或許才會說其實", "需要帶狀的課程"]) == "所以或許才會說其實需要帶狀的課程",
              "a sentence cut at a pause to think joins back without a break")
        check(SegmentText.join(["用 Claude", "整理"]) == "用 Claude整理", "Latin next to Chinese joins directly")
        check(SegmentText.join([" 前段 ", "", "後段"]) == "前段後段", "blank pieces and padding are dropped")
        print("\(checks - failed)/\(checks) speech segmenter checks passed")
        if failed > 0 { exit(1) }
    }
}
