import Foundation

/// Reading-based lookup of vocabulary terms in a transcript. It only reports
/// where a span sounds like (or was previously misheard as) a term; it never
/// edits the transcript. The polish model decides from context whether to use it.
enum VocabularyPhonetics {
    struct Hint: Equatable {
        let span: String
        let term: String
    }

    /// Toneless pinyin per character, or nil when any character is not Han.
    /// Each character is read on its own, so a polyphone always gets the same
    /// default reading on both sides of a comparison.
    static func syllables(_ text: String) -> [String]? {
        var result: [String] = []
        for character in text {
            guard isHan(character) else { return nil }
            result.append(syllable(character))
        }
        return result
    }

    /// Non-overlapping hints, longest terms first. A span qualifies when it is a
    /// recorded misheard form, or it reads the same as a term while being
    /// different characters. Only Han terms of two or more characters take
    /// part: single characters and Latin words such as cloud/code match far too
    /// much ordinary speech. Two-character terms must also match tones, since
    /// toneless pairs such as 現實/賢士 and 搬到/辦道 are everyday words.
    static func hints(in transcript: String,
                      entries: [(wrong: String, correct: String)],
                      maxHints: Int = 8) -> [Hint] {
        guard maxHints > 0 else { return [] }
        let chars = Array(transcript)
        var readings: [String?] = chars.map { isHan($0) ? syllable($0, keepTone: true) : nil }
        var candidates: [(wrong: String, correct: String, key: [String])] = []
        var seen = Set<String>()
        for entry in entries {
            let correct = entry.correct.trimmingCharacters(in: .whitespacesAndNewlines)
            let wrong = entry.wrong.trimmingCharacters(in: .whitespacesAndNewlines)
            guard correct.count >= 2, correct.count <= 16,
                  let key = tonedSyllables(correct) else { continue }
            let usableWrong = (wrong != correct && wrong.count >= 2 && syllables(wrong) != nil) ? wrong : ""
            guard seen.insert(correct + "\u{1F}" + usableWrong).inserted else { continue }
            candidates.append((usableWrong, correct, key))
        }
        candidates.sort { $0.correct.count > $1.correct.count }

        // Spans already spelled as some term are correct; never flag inside them.
        var claimed = [Bool](repeating: false, count: chars.count)
        for candidate in candidates {
            for start in occurrences(of: Array(candidate.correct), in: chars) {
                for i in start..<(start + candidate.correct.count) { claimed[i] = true }
            }
        }

        var hints: [Hint] = []
        func claim(_ start: Int, _ length: Int, term: String) {
            for i in start..<(start + length) { claimed[i] = true; readings[i] = nil }
            hints.append(Hint(span: String(chars[start..<(start + length)]), term: term))
        }
        for candidate in candidates where !candidate.wrong.isEmpty {
            for start in occurrences(of: Array(candidate.wrong), in: chars)
            where !claimed[start..<(start + candidate.wrong.count)].contains(true) {
                guard hints.count < maxHints else { return hints }
                claim(start, candidate.wrong.count, term: candidate.correct)
            }
        }
        for candidate in candidates {
            let n = candidate.key.count
            guard chars.count >= n else { continue }
            var start = 0
            while start + n <= chars.count {
                let window = readings[start..<(start + n)]
                if !claimed[start..<(start + n)].contains(true),
                   window.elementsEqual(candidate.key, by: { sameReading($0, $1, toned: n == 2) }) {
                    guard hints.count < maxHints else { return hints }
                    claim(start, n, term: candidate.correct)
                    start += n
                } else {
                    start += 1
                }
            }
        }
        return hints
    }

    private static func tonedSyllables(_ text: String) -> [String]? {
        guard syllables(text) != nil else { return nil }
        return text.map { syllable($0, keepTone: true) }
    }

    private static func sameReading(_ heard: String?, _ term: String, toned: Bool) -> Bool {
        guard let heard else { return false }
        return toned ? heard == term : stripTone(heard) == stripTone(term)
    }

    private static func occurrences(of pattern: [Character], in chars: [Character]) -> [Int] {
        guard !pattern.isEmpty, chars.count >= pattern.count else { return [] }
        return (0...(chars.count - pattern.count)).filter {
            chars[$0..<($0 + pattern.count)].elementsEqual(pattern)
        }
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { $0.properties.isIdeographic }
    }

    private static func syllable(_ character: Character, keepTone: Bool = false) -> String {
        let mutable = NSMutableString(string: String(character))
        CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false)
        let toned = (mutable as String).lowercased().filter { !$0.isWhitespace }
        return keepTone ? toned : stripTone(toned)
    }

    private static func stripTone(_ reading: String) -> String {
        let mutable = NSMutableString(string: reading)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        return mutable as String
    }
}
