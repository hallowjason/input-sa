import Foundation

/// Finds where a long recording can be cut so earlier parts are recognised and
/// polished while the speaker is still talking. Works on 16 kHz mono Int16 PCM.
/// Pure: no audio engine or clock, so the rules are unit-testable.
enum SpeechSegmenter {
    static let sampleRate = 16_000
    static let frameSamples = 320  // 20 ms

    struct Rules {
        var minimumSeconds = 6.0     // never cut a piece shorter than this
        var silenceSeconds = 0.6     // a pause this long ends a piece
        var maximumSeconds = 25.0    // no pause by then: cut at the quietest frame
        var forcedWindowSeconds = 3.0
    }

    /// Byte offset (into `pcm`, little-endian Int16) of the next cut, or nil when
    /// the piece should keep growing. A pause cut lands in the middle of the pause.
    static func nextCut(in pcm: Data, rules: Rules = Rules()) -> Int? {
        let peaks = framePeaks(pcm)
        let minFrame = frames(rules.minimumSeconds)
        let maxFrame = frames(rules.maximumSeconds)
        let silenceFrames = max(1, frames(rules.silenceSeconds))
        guard peaks.count > minFrame else { return nil }
        let quiet = threshold(peaks)

        var runStart: Int?
        for (i, peak) in peaks.prefix(maxFrame).enumerated() {
            if peak < quiet {
                if runStart == nil { runStart = i }
                // A pause that began before the minimum still counts once it
                // reaches past it; the cut then stays inside the pause.
                if let start = runStart, i - start + 1 >= silenceFrames, i >= minFrame {
                    return max(start + silenceFrames / 2, minFrame) * frameSamples * 2
                }
            } else {
                runStart = nil
            }
        }
        guard peaks.count >= maxFrame else { return nil }
        let window = max(minFrame, maxFrame - frames(rules.forcedWindowSeconds))..<maxFrame
        let quietest = window.min { peaks[$0] < peaks[$1] } ?? (maxFrame - 1)
        return (quietest + 1) * frameSamples * 2
    }

    /// True when no frame reaches the "the mic heard nothing" level used by the
    /// dictation guard (peak 0.02). Such a piece is not sent to Whisper, which
    /// answers silence with invented lines such as 「謝謝觀看」.
    static func isSilent(_ pcm: Data) -> Bool {
        (framePeaks(pcm).max() ?? 0) < 0.02
    }

    /// Lines Whisper invents for breath noise or a keyboard click after the last word.
    /// A 0.9 s tail came back as "Thank you." and was pasted after a Chinese sentence.
    private static let inventedLines: Set<String> = [
        "thankyou", "thankyouforwatching", "thanksforwatching", "thankyouverymuch", "you", "bye", "byebye",
        "謝謝觀看", "謝謝收看", "感謝觀看", "感謝收看", "謝謝大家觀看", "謝謝大家收看", "多謝您收睇",
        "請訂閱", "請不吝點贊訂閱轉發打賞支持明鏡與點點欄目",
    ]

    /// True when one piece of a longer recording is, in full, such a line. Only for
    /// pieces and the tail: a short recording that is just "Thank you" stays.
    static func isInventedLine(_ text: String) -> Bool {
        let key = String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        }))
        return inventedLines.contains(key) || key.hasPrefix("字幕由") || key.hasPrefix("字幕by")
    }

    /// Peak per 20 ms frame, 0...1. A trailing partial frame is ignored.
    static func framePeaks(_ pcm: Data) -> [Float] {
        let count = pcm.count / 2 / frameSamples
        guard count > 0 else { return [] }
        return pcm.withUnsafeBytes { raw -> [Float] in
            let samples = raw.bindMemory(to: Int16.self)
            return (0..<count).map { frame in
                var peak: Int32 = 0
                for i in (frame * frameSamples)..<((frame + 1) * frameSamples) {
                    peak = max(peak, abs(Int32(Int16(littleEndian: samples[i]))))
                }
                return Float(peak) / 32768
            }
        }
    }

    /// Quiet means well below speech: 2.5× the room's noise floor (10th
    /// percentile frame), kept between 0.015 and 0.06. The fixed 0.02 used for
    /// "the mic heard nothing" would never fire in a noisy room.
    static func threshold(_ peaks: [Float]) -> Float {
        guard !peaks.isEmpty else { return 0.02 }
        let floor = peaks.sorted()[peaks.count / 10]
        return min(0.06, max(0.015, floor * 2.5))
    }

    private static func frames(_ seconds: Double) -> Int {
        Int((seconds * Double(sampleRate) / Double(frameSamples)).rounded())
    }
}

/// Joins recognised or polished pieces of one dictation. Pieces are cut at
/// pauses, and a pause is often mid-sentence (stopping to think), so Chinese
/// pieces join directly; a line break there would split the sentence. Latin
/// words or numbers on both sides get a space (「Claude」+「Code」).
enum SegmentText {
    static func join(_ pieces: [String]) -> String {
        var result = ""
        for raw in pieces {
            let piece = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            if let last = result.last, let first = piece.first,
               last.isASCII, first.isASCII, isWord(last), isWord(first) {
                result += " "
            }
            result += piece
        }
        return result
    }

    private static func isWord(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }
}
