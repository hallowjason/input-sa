import Foundation

/// Decides whether the user's edit to freshly dictated text is a recognition
/// fix worth remembering as a vocabulary entry ("道清" corrected to "道親").
/// Pure: the caller supplies the field text before and after, and a word
/// tokenizer. Biased to learn too little rather than too much, because a bad
/// entry keeps steering every later polish.
enum VocabularyLearning {
    struct Pair: Equatable {
        let wrong: String
        let correct: String
    }

    enum Verdict: Equatable {
        case learned([Pair])
        /// Keep watching: nothing changed yet, or no edit qualifies so far.
        case wait(String)
        /// Stop watching: the dictated text was rewritten, removed or sent.
        case stop(String)
    }

    /// Longest replaced or replacing piece, in characters.
    static let maxSideLength = 8
    static let maxEdits = 2
    static let minTerm = 2
    static let maxTerm = 6
    /// At most this share of the dictated text may change (in tenths).
    static let maxChangedTenths = 3
    /// The differing middle of the two texts must fit this to be compared.
    static let maxDiffWindow = 600
    /// Han characters around the change handed to the tokenizer, per side.
    static let tokenContext = 24

    /// One replaced stretch: characters removed at `oldStart` in the old text,
    /// characters inserted at `newStart` in the new one.
    struct Edit: Equatable {
        let oldStart: Int
        let removed: [Character]
        let newStart: Int
        let inserted: [Character]
    }

    /// Character-level edits from `old` to `new` (shared start and end
    /// trimmed, then a longest-common-subsequence walk). nil when the
    /// differing middle is too large to compare.
    static func edits(from old: [Character], to new: [Character]) -> [Edit]? {
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let a = Array(old[prefix..<(old.count - suffix)])
        let b = Array(new[prefix..<(new.count - suffix)])
        if a.isEmpty && b.isEmpty { return [] }
        guard a.count <= maxDiffWindow, b.count <= maxDiffWindow else { return nil }
        let n = a.count, m = b.count
        var table = [[UInt16]](repeating: [UInt16](repeating: 0, count: m + 1), count: n + 1)
        if n > 0, m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
                }
            }
        }
        var result: [Edit] = []
        var i = 0, j = 0
        var startOld = -1, startNew = -1
        var removed: [Character] = [], inserted: [Character] = []
        func flush() {
            if !removed.isEmpty || !inserted.isEmpty {
                result.append(Edit(oldStart: prefix + startOld, removed: removed,
                                   newStart: prefix + startNew, inserted: inserted))
            }
            removed = []; inserted = []; startOld = -1
        }
        while i < n || j < m {
            if i < n, j < m, a[i] == b[j] {
                flush(); i += 1; j += 1
                continue
            }
            if startOld < 0 { startOld = i; startNew = j }
            if j < m, i == n || table[i][j + 1] >= table[i + 1][j] {
                inserted.append(b[j]); j += 1
            } else {
                removed.append(a[i]); i += 1
            }
        }
        flush()
        return result
    }

    /// Start of the last exact occurrence of `needle` in `text`.
    static func locate(_ needle: [Character], in text: [Character]) -> Int? {
        guard !needle.isEmpty, text.count >= needle.count else { return nil }
        var start = text.count - needle.count
        while start >= 0 {
            if text[start] == needle[0], text[start..<(start + needle.count)].elementsEqual(needle) { return start }
            start -= 1
        }
        return nil
    }

    /// `baseline` is the field right after the paste (it must contain
    /// `injected` verbatim), `current` a later, settled value. `tokens`
    /// splits a run of Han text into words, as character ranges.
    static func evaluate(injected: String, baseline: String, current: String,
                         tokens: (String) -> [Range<Int>]) -> Verdict {
        let dictated = Array(injected), old = Array(baseline), new = Array(current)
        guard dictated.count >= minTerm else { return .stop("dictation too short") }
        guard let start = locate(dictated, in: old) else { return .stop("dictated text not in field") }
        guard !new.isEmpty else { return .stop("field cleared or sent") }
        let span = start..<(start + dictated.count)
        guard let all = edits(from: old, to: new) else { return .stop("edit too large") }

        // Typing before or after the dictated text is not a correction of it.
        var inside: [Edit] = []
        for edit in all {
            let end = edit.oldStart + edit.removed.count
            if edit.removed.isEmpty {
                if edit.oldStart > span.lowerBound, edit.oldStart < span.upperBound { inside.append(edit) }
                continue
            }
            if end <= span.lowerBound || edit.oldStart >= span.upperBound { continue }
            guard edit.oldStart >= span.lowerBound, end <= span.upperBound else {
                return .stop("edit crosses the dictated text")
            }
            inside.append(edit)
        }
        guard !inside.isEmpty else { return .wait("no edit") }
        let changed = inside.reduce(0) { $0 + max($1.removed.count, $1.inserted.count) }
        guard changed * 10 <= dictated.count * maxChangedTenths else { return .stop("dictated text rewritten") }
        guard inside.count <= maxEdits else { return .stop("too many edits") }

        var pairs: [Pair] = []
        for edit in inside {
            let others = inside.filter { $0 != edit }
            if let pair = pair(for: edit, others: others, new: new, tokens: tokens), !pairs.contains(pair) {
                pairs.append(pair)
            }
        }
        return pairs.isEmpty ? .wait("no word-level fix") : .learned(pairs)
    }

    // MARK: - One edit

    private static func pair(for edit: Edit, others: [Edit], new: [Character],
                             tokens: (String) -> [Range<Int>]) -> Pair? {
        // Only replacements: pure insertions and deletions are not mishearings.
        guard !edit.removed.isEmpty, !edit.inserted.isEmpty,
              edit.removed.count <= maxSideLength, edit.inserted.count <= maxSideLength else { return nil }
        // Punctuation, spacing and digit changes are formatting, not words.
        let removedCore = edit.removed.filter { $0.isLetter }, insertedCore = edit.inserted.filter { $0.isLetter }
        guard !removedCore.isEmpty, !insertedCore.isEmpty, removedCore != insertedCore,
              edit.removed.allSatisfy(isWordCharacter), edit.inserted.allSatisfy(isWordCharacter) else { return nil }
        let change = edit.newStart..<(edit.newStart + edit.inserted.count)
        let term: Range<Int>?
        if edit.removed.allSatisfy(isHan), edit.inserted.allSatisfy(isHan) {
            guard soundsLikeMishearing(edit.removed, edit.inserted) else { return nil }
            term = hanTerm(around: change, in: new, tokens: tokens)
        } else if !edit.removed.contains(where: isHan), !edit.inserted.contains(where: isHan) {
            term = latinWord(around: change, in: new)
        } else {
            return nil   // script changed (Han ↔ Latin): reading cannot be compared
        }
        guard let range = term, range.count >= minTerm else { return nil }
        // Another edit inside the term would make its wrong form unknowable.
        guard !others.contains(where: { $0.newStart < range.upperBound && $0.newStart + max($0.inserted.count, 1) > range.lowerBound })
        else { return nil }
        let correct = String(new[range])
        let wrong = String(new[range.lowerBound..<change.lowerBound]) + String(edit.removed)
            + String(new[change.upperBound..<range.upperBound])
        guard wrong != correct else { return nil }
        if correct.allSatisfy({ !isHan($0) }) {
            guard (minTerm...32).contains(correct.count), (minTerm...32).contains(wrong.count),
                  correct.contains(where: { $0.isLetter }),
                  distance(Array(wrong.lowercased()), Array(correct.lowercased())) <= max(2, correct.count / 3)
            else { return nil }
        } else {
            guard (minTerm...maxTerm).contains(correct.count), wrong.count == correct.count else { return nil }
        }
        return Pair(wrong: wrong, correct: correct)
    }

    /// Han replacement: same length, every changed character reads alike
    /// (toneless, with the zh/z, ch/c, sh/s, n/l and -ng/-n pairs merged),
    /// and not only function words whose look-alikes are everyday choices
    /// (他/她, 的/得, 在/再, 做/作).
    static func soundsLikeMishearing(_ removed: [Character], _ inserted: [Character]) -> Bool {
        guard removed.count == inserted.count else { return false }
        let changed = zip(removed, inserted).filter { $0 != $1 }
        guard !changed.isEmpty else { return false }
        if changed.allSatisfy({ functionCharacters.contains($0.0) || functionCharacters.contains($0.1) }) { return false }
        for (heard, meant) in changed {
            guard let a = VocabularyPhonetics.syllables(String(heard))?.first,
                  let b = VocabularyPhonetics.syllables(String(meant))?.first,
                  fuzzyReading(a) == fuzzyReading(b) else { return false }
        }
        return true
    }

    static func fuzzyReading(_ syllable: String) -> String {
        var s = syllable.lowercased()
        for (from, to) in [("zh", "z"), ("ch", "c"), ("sh", "s")] where s.hasPrefix(from) {
            s = to + s.dropFirst(from.count)
            break
        }
        if s.hasPrefix("l") { s = "n" + s.dropFirst() }
        if s.hasSuffix("ng") { s = String(s.dropLast()) }
        return s
    }

    /// Pronouns, particles and grammar words: never learned on their own and
    /// never borrowed as the second character of a term.
    static let functionCharacters: Set<Character> = Set(
        "他她它牠祂妳你您我們的得地在再做作那哪吧把被了呢嗎麼么啊呀喔哦耶欸唄啦嘛著着是就也都很和與跟及或而且但又還才已以為爲於于個這")

    /// The word containing the change, from the tokenizer, clipped to the Han
    /// run around it. A one-character word borrows one neighbour only when
    /// exactly one side is itself a one-character word (rare names and terms
    /// are split into single characters; ordinary words are not), and never
    /// a function word.
    static func hanTerm(around change: Range<Int>, in text: [Character],
                        tokens: (String) -> [Range<Int>]) -> Range<Int>? {
        var runStart = change.lowerBound
        while runStart > 0, change.lowerBound - runStart < tokenContext, isHan(text[runStart - 1]) { runStart -= 1 }
        var runEnd = change.upperBound
        while runEnd < text.count, runEnd - change.upperBound < tokenContext, isHan(text[runEnd]) { runEnd += 1 }
        let words = tokens(String(text[runStart..<runEnd]))
            .map { ($0.lowerBound + runStart)..<($0.upperBound + runStart) }
            .map { max($0.lowerBound, runStart)..<min($0.upperBound, runEnd) }
            .filter { !$0.isEmpty }
        let covering = words.filter { $0.overlaps(change) }
        guard let first = covering.first else { return nil }
        var low = covering.map(\.lowerBound).min() ?? first.lowerBound
        var high = covering.map(\.upperBound).max() ?? first.upperBound
        low = min(low, change.lowerBound)
        high = max(high, change.upperBound)
        if high - low >= minTerm { return high - low <= maxTerm ? low..<high : nil }
        let left = words.first { $0.upperBound == low }
        let right = words.first { $0.lowerBound == high }
        let leftSingle = left?.count == 1 && !functionCharacters.contains(text[low - 1])
        let rightSingle = right?.count == 1 && !functionCharacters.contains(text[high])
        guard leftSingle != rightSingle else { return nil }
        return leftSingle ? (low - 1)..<high : low..<(high + 1)
    }

    /// The whole Latin word (letters and digits) containing the change.
    static func latinWord(around change: Range<Int>, in text: [Character]) -> Range<Int> {
        var low = change.lowerBound, high = change.upperBound
        while low > 0, isWordCharacter(text[low - 1]), !isHan(text[low - 1]) { low -= 1 }
        while high < text.count, isWordCharacter(text[high]), !isHan(text[high]) { high += 1 }
        return low..<high
    }

    static func isHan(_ c: Character) -> Bool {
        c.unicodeScalars.allSatisfy { $0.properties.isIdeographic }
    }

    /// Letters (any script, Han included) and digits — not punctuation or space.
    static func isWordCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || isHan(c)
    }

    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var row = [i] + [Int](repeating: 0, count: b.count)
            for j in 1...b.count {
                row[j] = min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = row
        }
        return previous[b.count]
    }
}
