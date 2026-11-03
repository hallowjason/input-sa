import Foundation

/// Bookkeeping for polishing one dictation piece by piece. Pieces are recognised
/// while the speaker talks; each is polished as soon as its text arrives, and
/// the results are put back together in order once the last piece is done.
/// A piece whose polish fails keeps its recognised text, as the whole-dictation
/// path does. Pure state: callers run the polish requests.
struct SegmentedPolish {
    enum Slot: Equatable {
        case pending
        case polished(String)
        case failed
    }

    private(set) var sources: [Int: String] = [:]
    private(set) var slots: [Int: Slot] = [:]

    /// Record a piece's recognised text; false when it was already started.
    mutating func start(index: Int, source: String) -> Bool {
        guard slots[index] == nil else { return false }
        sources[index] = source
        slots[index] = .pending
        return true
    }

    /// `polished` nil means the polish failed and the source stands.
    mutating func finish(index: Int, polished: String?) {
        guard slots[index] == .pending else { return }
        // A piece that was only a pause has nothing to polish and nothing to lose.
        if sources[index]?.isEmpty == true { slots[index] = .polished(""); return }
        let text = polished?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        slots[index] = text.isEmpty ? .failed : .polished(text)
    }

    func isComplete(count: Int) -> Bool {
        count > 0 && (0..<count).allSatisfy { index in
            guard let slot = slots[index] else { return false }
            return slot != .pending
        }
    }

    /// The joined result once pieces 0..<count are all finished.
    func output(count: Int) -> (text: String, polishedText: String, anyFailed: Bool)? {
        guard isComplete(count: count) else { return nil }
        var pieces: [String] = []
        var polishedPieces: [String] = []
        var anyFailed = false
        for index in 0..<count {
            switch slots[index] {
            case .polished(let text):
                pieces.append(text); polishedPieces.append(text)
            default:
                pieces.append(sources[index] ?? ""); anyFailed = true
            }
        }
        return (SegmentText.join(pieces), SegmentText.join(polishedPieces), anyFailed)
    }

    /// Recognised text of the pieces before `index`, newest last, for the polish
    /// prompt's prior-context block. Limited to the last `limit` characters.
    func context(before index: Int, limit: Int = 240) -> String? {
        let earlier = SegmentText.join((0..<index).compactMap { sources[$0] })
        guard !earlier.isEmpty else { return nil }
        return String(earlier.suffix(limit))
    }
}
