import Foundation

@main
struct SegmentedPolishTests {
    static func main() {
        var failed = 0
        var checks = 0
        func check(_ condition: Bool, _ label: String) {
            checks += 1
            if !condition { failed += 1; print("FAIL: \(label)") }
        }
        var state = SegmentedPolish()
        check(state.start(index: 0, source: "今天開會"), "first piece starts")
        check(!state.start(index: 0, source: "重複"), "a piece cannot start twice")
        check(state.context(before: 0) == nil, "the first piece has no earlier context")
        check(state.start(index: 1, source: "明天出貨"), "second piece starts")
        check(state.context(before: 1) == "今天開會", "later pieces see earlier recognised text")
        state.finish(index: 1, polished: "明天出貨。")
        check(!state.isComplete(count: 2) && state.output(count: 2) == nil, "not complete while an earlier piece is pending")
        state.finish(index: 0, polished: "今天開會，")
        check(state.isComplete(count: 2), "complete once every piece finished, in any order")
        check(state.output(count: 2)?.text == "今天開會，明天出貨。", "pieces are joined in recording order")
        check(state.output(count: 2)?.anyFailed == false, "no fallback when every piece polished")
        check(!state.isComplete(count: 3), "a tail that never started keeps it incomplete")

        var failing = SegmentedPolish()
        _ = failing.start(index: 0, source: "原文一")
        _ = failing.start(index: 1, source: "原文二")
        failing.finish(index: 0, polished: nil)
        failing.finish(index: 1, polished: "   ")
        let fallback = failing.output(count: 2)
        check(fallback?.text == "原文一原文二" && fallback?.anyFailed == true, "failed or empty polish keeps the recognised text")
        check(fallback?.polishedText == "", "AI text only holds what the model returned")
        failing.finish(index: 0, polished: "遲到的結果")
        check(failing.output(count: 2)?.text == "原文一原文二", "a late result cannot overwrite a finished piece")

        var long = SegmentedPolish()
        _ = long.start(index: 0, source: String(repeating: "甲", count: 300))
        _ = long.start(index: 1, source: "乙")
        check(long.context(before: 2, limit: 10) == String(repeating: "甲", count: 9) + "乙", "context keeps only the newest characters")
        check(!SegmentedPolish().isComplete(count: 0), "zero pieces is never complete")
        var pause = SegmentedPolish()
        _ = pause.start(index: 0, source: "")
        _ = pause.start(index: 1, source: "後段")
        pause.finish(index: 0, polished: nil)
        pause.finish(index: 1, polished: "後段。")
        check(pause.output(count: 2)?.text == "後段。" && pause.output(count: 2)?.anyFailed == false,
              "a silent piece is neither text nor a fallback")
        print("\(checks - failed)/\(checks) segmented polish checks passed")
        if failed > 0 { exit(1) }
    }
}
