import Foundation

// Synthetic text only. Run through tools/test.sh.

var passed = 0
var failed = 0

func check(_ label: String, _ cond: Bool) {
    if cond { passed += 1; print("  PASS: \(label)") }
    else    { failed += 1; print("  FAIL: \(label)") }
}

/// Greedy longest match against a small lexicon; everything else is one
/// character per word (what a real tokenizer does with rare terms).
func tokenizer(_ lexicon: [String]) -> (String) -> [Range<Int>] {
    { text in
        let chars = Array(text)
        var result: [Range<Int>] = []
        var i = 0
        while i < chars.count {
            let match = lexicon.map(Array.init).filter { word in
                i + word.count <= chars.count && Array(chars[i..<(i + word.count)]) == word
            }.max { $0.count < $1.count }
            let length = match?.count ?? 1
            result.append(i..<(i + length))
            i += length
        }
        return result
    }
}

let common = tokenizer(["編號", "填好", "怡君", "部署", "下午", "開會", "明天", "後天", "謝謝", "說好", "很快"])

func verdict(_ injected: String, _ edited: String, before: String = "", after: String = "",
             tokens: @escaping (String) -> [Range<Int>] = common) -> VocabularyLearning.Verdict {
    VocabularyLearning.evaluate(injected: injected, baseline: before + injected + after,
                                current: before + edited + after, tokens: tokens)
}

func learned(_ v: VocabularyLearning.Verdict) -> [VocabularyLearning.Pair] {
    if case .learned(let pairs) = v { return pairs }
    return []
}

func isWait(_ v: VocabularyLearning.Verdict) -> Bool { if case .wait = v { return true }; return false }
func isStop(_ v: VocabularyLearning.Verdict) -> Bool { if case .stop = v { return true }; return false }

typealias P = VocabularyLearning.Pair

@main
enum VocabularyLearningTests {
    static func main() {
        // Diff
        let e = VocabularyLearning.edits(from: Array("請把道清編號填好"), to: Array("請把道親編號填好")) ?? []
        check("single substitution found at its position",
              e == [VocabularyLearning.Edit(oldStart: 3, removed: ["清"], newStart: 3, inserted: ["親"])])
        check("identical texts have no edits", VocabularyLearning.edits(from: Array("一樣"), to: Array("一樣")) == [])
        check("two separate edits", (VocabularyLearning.edits(from: Array("甲乙丙丁戊"), to: Array("甲X丙丁Y")) ?? []).count == 2)
        check("oversized middle is not compared",
              VocabularyLearning.edits(from: Array(String(repeating: "甲", count: 700)),
                                       to: Array(String(repeating: "乙", count: 700))) == nil)

        // Readings
        check("front and back nasals merge", VocabularyLearning.fuzzyReading("qing") == VocabularyLearning.fuzzyReading("qin"))
        check("retroflex merges", VocabularyLearning.fuzzyReading("zhi") == VocabularyLearning.fuzzyReading("zi"))
        check("n and l merge", VocabularyLearning.fuzzyReading("lan") == VocabularyLearning.fuzzyReading("nan"))
        check("different syllables stay apart", VocabularyLearning.fuzzyReading("ming") != VocabularyLearning.fuzzyReading("hou"))

        // The motivating case
        check("道清 → 道親 is learned with its neighbour",
              learned(verdict("請把道清編號填好", "請把道親編號填好", before: "前文：", after: "。")) == [P(wrong: "道清", correct: "道親")])
        check("a name fixed inside a known word",
              learned(verdict("請聯絡林一君小姐", "請聯絡林怡君小姐")) == [P(wrong: "林一君", correct: "林怡君")]
              || learned(verdict("請聯絡林一君小姐", "請聯絡林怡君小姐")) == [P(wrong: "一君", correct: "怡君")])
        check("English spelling fix learns the whole word",
              learned(verdict("我在用 Kubernetis 部署", "我在用 Kubernetes 部署")) == [P(wrong: "Kubernetis", correct: "Kubernetes")])
        check("two separate fixes are both learned",
              learned(verdict("把道清編號給林一君好嗎", "把道親編號給林怡君好嗎")).count == 2)

        // Not learned: everyday look-alikes and meaning edits
        check("他 → 她 is not learned", isWait(verdict("我跟他說好了", "我跟她說好了")))
        check("的 → 得 is not learned", isWait(verdict("他跑的很快", "他跑得很快")))
        check("在 → 再 is not learned", isWait(verdict("明天在說吧", "明天再說吧")))
        check("a different word (meaning edit) is not learned", isWait(verdict("明天下午開會", "後天下午開會")))
        check("single character with words on both sides is not learned",
              isWait(verdict("編號清填好", "編號親填好")))
        check("ambiguous single character (one-character words on both sides) is not learned",
              isWait(verdict("請聯絡林一君", "請聯絡林怡君", tokens: tokenizer([]))))
        check("punctuation change is not learned", isWait(verdict("好，謝謝你們", "好。謝謝你們")))
        check("digit change is not learned", isWait(verdict("下午3點開會", "下午4點開會")))
        check("script change (Han to Latin) is not learned", learned(verdict("我在用可八奈部署", "我在用K8s部署")).isEmpty)
        check("script change inside a long sentence waits (rule, not size)",
              isWait(verdict("今天我在用可八奈部署服務給大家看一下", "今天我在用K8s部署服務給大家看一下")))
        check("insertion inside a long sentence waits (rule, not size)",
              isWait(verdict("請把編號填好並且在週五之前交給我們", "請把道親編號填好並且在週五之前交給我們")))
        check("insertion only is not learned", learned(verdict("請把編號填好", "請把道親編號填好")).isEmpty)
        check("deletion only is not learned", isWait(verdict("請把道親編號填好", "請把編號填好")))

        // Watching stops or waits
        check("no edit yet: wait", isWait(verdict("請把道清編號填好", "請把道清編號填好")))
        check("typing after the dictation is not an edit of it",
              isWait(verdict("請把道清編號填好", "請把道清編號填好", after: "", tokens: common))
              && isWait(VocabularyLearning.evaluate(injected: "請把道清編號填好", baseline: "請把道清編號填好",
                                                    current: "請把道清編號填好，謝謝", tokens: common)))
        check("rewritten dictation stops", isStop(verdict("請把道清編號填好", "明天再說")))
        check("three edits stop", isStop(verdict("甲乙丙丁戊己庚辛壬癸子丑寅卯辰巳", "甲X丙丁Y己庚Z壬癸子丑寅卯辰巳")))
        check("cleared field stops", isStop(VocabularyLearning.evaluate(injected: "請把編號填好", baseline: "請把編號填好",
                                                                        current: "", tokens: common)))
        check("dictation missing from the field stops",
              isStop(VocabularyLearning.evaluate(injected: "請把編號填好", baseline: "別的內容", current: "別的內容。", tokens: common)))
        check("edit crossing the dictation's edge stops",
              isStop(VocabularyLearning.evaluate(injected: "道清編號", baseline: "前文道清編號", current: "前X清編號", tokens: common)))

        // Entry metadata
        let auto = DojoCorrectionTable.Entry(wrong: "道清", correct: "道親", origin: DojoCorrectionTable.Entry.autoEditOrigin,
                                             addedAt: "2026-12-10T09:00:00Z")
        let autoData = (try? JSONEncoder().encode(auto)) ?? Data()
        let roundTrip = try? JSONDecoder().decode(DojoCorrectionTable.Entry.self, from: autoData)
        check("auto entry keeps origin and time", roundTrip?.isAutoLearned == true && roundTrip?.addedAt == "2026-12-10T09:00:00Z")
        let manualData = (try? JSONEncoder().encode(DojoCorrectionTable.Entry(wrong: "a", correct: "b"))) ?? Data()
        check("manual entry writes no new keys", !(String(data: manualData, encoding: .utf8) ?? "").contains("origin"))
        let legacy = try? JSONDecoder().decode(DojoCorrectionTable.Entry.self,
                                               from: Data(#"{"wrong":"x","correct":"y","tier":"always","phonetic":false}"#.utf8))
        check("legacy entry still loads", legacy?.correct == "y" && legacy?.origin == nil && legacy?.isAutoLearned == false)

        print("\n\(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
