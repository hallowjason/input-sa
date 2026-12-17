import Foundation

/// Personal and shared vocabulary references. The legacy class name, JSON path,
/// and wire fields are retained so existing dictionaries continue to load.
/// Entries provide bounded context to AI; they never rewrite a transcript.
final class DojoCorrectionTable {
    struct Entry: Codable {
        let wrong: String
        let correct: String
        // Legacy storage/API metadata only. Neither field enables replacement.
        let tier: String
        let phonetic: Bool
        /// Where an entry came from when not typed by the user ("auto-edit":
        /// learned from an edit after dictation). Absent on older entries and
        /// never sent to the shared vocabulary.
        let origin: String?
        /// ISO 8601 time the entry was added automatically.
        let addedAt: String?

        enum CodingKeys: String, CodingKey {
            case wrong, correct, tier, phonetic, origin, addedAt
        }

        static let autoEditOrigin = "auto-edit"

        // Shared-vocabulary servers still accept "always"/"dojoOnly" on the wire.
        // New entries use compatible metadata without opting into phonetic rules.
        init(wrong: String, correct: String, tier: String = "always", phonetic: Bool = false,
             origin: String? = nil, addedAt: String? = nil) {
            self.wrong = wrong
            self.correct = correct
            self.tier = tier
            self.phonetic = phonetic
            self.origin = origin
            self.addedAt = addedAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            wrong = try c.decode(String.self, forKey: .wrong)
            correct = try c.decode(String.self, forKey: .correct)
            tier = try c.decodeIfPresent(String.self, forKey: .tier) ?? "always"
            phonetic = try c.decodeIfPresent(Bool.self, forKey: .phonetic) ?? false
            origin = try c.decodeIfPresent(String.self, forKey: .origin)
            addedAt = try c.decodeIfPresent(String.self, forKey: .addedAt)
        }

        var isAutoLearned: Bool { origin == Self.autoEditOrigin }
    }

    /// Posted on the main thread after an automatic addition is saved, so an
    /// open vocabulary list reloads before the user can edit stale rows.
    static let didChangeNotification = Notification.Name("com.inputsa.vocabularyDidChange")

    // The editor only writes personal entries; shared entries remain a read-only
    // cache. Reference selection merges them without changing either source.
    private var _personal: [Entry]
    private var _shared: [Entry]

    var personalEntries: [Entry] { _personal }
    var sharedEntries: [Entry] { _shared }

    static let shared = DojoCorrectionTable()

    init(personal: [Entry], shared: [Entry]) {
        _personal = personal
        _shared = shared
    }

    convenience init(entries: [Entry]) {
        self.init(personal: entries, shared: [])
    }

    convenience init() {
        self.init(personal: Self.loadPersonalEntries(), shared: Self.loadSharedEntries())
    }

    /// Select whole reference terms without transforming the supplied transcript.
    /// All legacy tiers participate. Terms this utterance mentions rank first:
    /// spelled out, said in a recorded misheard form, or with the same reading
    /// (see `pronunciationHints`). Otherwise personal entries precede shared
    /// entries. Ranking only orders references; it never edits the transcript.
    ///
    /// Limits bound the vocabulary's contribution to the on-device model's small
    /// context window. Oversized entries stay saved but are skipped, not truncated.
    func preferredTerms(
        for transcript: String,
        maxTerms: Int = 80,
        maxCharacters: Int = 800,
        maxTermCharacters: Int = 64
    ) -> [String] {
        guard maxTerms > 0, maxCharacters > 0, maxTermCharacters > 0 else { return [] }
        let merged = mergedEntries
        let heard = Set(pronunciationHints(for: transcript, maxHints: 16).map(\.term))
        var seen = Set<String>()
        var mentioned: [String] = []
        var remaining: [String] = []
        for entry in merged {
            // Old numeric replacement patterns are not literal vocabulary.
            // Retain them on disk so no user data is silently deleted.
            guard !entry.wrong.contains("{num}"), !entry.correct.contains("{num}") else { continue }
            let term = entry.correct.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, term.count <= maxTermCharacters,
                  seen.insert(term).inserted else { continue }
            if heard.contains(term) || transcript.range(of: term, options: .caseInsensitive) != nil {
                mentioned.append(term)
            } else {
                remaining.append(term)
            }
        }

        var selected: [String] = []
        var usedCharacters = 0
        for term in mentioned + remaining {
            guard selected.count < maxTerms else { break }
            let cost = term.count + (selected.isEmpty ? 0 : 1)
            guard cost <= maxCharacters - usedCharacters else { continue }
            selected.append(term)
            usedCharacters += cost
        }
        return selected
    }

    /// Spans in the transcript that were previously misheard as, or sound the
    /// same as, a Han vocabulary term. Reference only; the transcript is unchanged.
    func pronunciationHints(for transcript: String, maxHints: Int = 8) -> [VocabularyPhonetics.Hint] {
        guard !transcript.isEmpty else { return [] }
        let pairs = mergedEntries
            .filter { !$0.wrong.contains("{num}") && !$0.correct.contains("{num}") }
            .map { (wrong: $0.wrong, correct: $0.correct) }
        return VocabularyPhonetics.hints(in: transcript, entries: pairs, maxHints: maxHints)
    }

    private var mergedEntries: [Entry] {
        let personalKeys = Set(_personal.map(Self.dedupKey))
        return _personal + _shared.filter { !personalKeys.contains(Self.dedupKey($0)) }
    }

    /// Keep personal overrides of an existing shared mishearing, even though the
    /// wrong form now serves only as metadata rather than a replacement pattern.
    private static func dedupKey(_ entry: Entry) -> String {
        let wrong = entry.wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        let correct = entry.correct.trimmingCharacters(in: .whitespacesAndNewlines)
        return (wrong.isEmpty || wrong == correct) ? "c:\(correct)" : "w:\(wrong)"
    }

    func reload() {
        _personal = Self.loadPersonalEntries()
        _shared = Self.loadSharedEntries()
    }

    /// Save only the personal table, atomically. Existing legacy metadata is
    /// encoded unchanged, and failed writes leave the in-memory table intact.
    @discardableResult
    func save(_ newEntries: [Entry]) -> Bool {
        guard let supportURL = Self.applicationSupportURL else { return false }
        do {
            try FileManager.default.createDirectory(
                at: supportURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(CorrectionFile(entries: newEntries))
            try data.write(to: supportURL, options: .atomic)
        } catch {
            NSLog("[InputSa] DojoCorrectionTable: save failed — \(error)")
            return false
        }
        _personal = newEntries
        return true
    }

    // MARK: - Loading

    private struct CorrectionFile: Codable {
        let entries: [Entry]
    }

    /// Application Support copy the user edits.
    private static var applicationSupportURL: URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        return base
            .appendingPathComponent("InputSa", isDirectory: true)
            .appendingPathComponent("dojo_corrections.json")
    }

    /// Community-synced cache the sync layer writes (`dojo_shared.json`), same
    /// directory and `{"entries":[...]}` shape as the personal file. Owned here
    /// (not in DojoSharedSync) so this file stays self-contained for the
    /// standalone unit tests.
    static var sharedCacheURL: URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else { return nil }
        return base
            .appendingPathComponent("InputSa", isDirectory: true)
            .appendingPathComponent("dojo_shared.json")
    }

    /// Bundled seed shipped inside the app.
    private static var bundledSeedURL: URL? {
        Bundle.main.url(forResource: "dojo_corrections", withExtension: "json", subdirectory: "dojo")
            ?? Bundle.main.url(forResource: "dojo_corrections", withExtension: "json")
    }

    /// Shared (community) cache the sync layer writes. Read-only, no seeding —
    /// absent until the first successful `DojoSharedSync.syncNow()`. Returns `[]`
    /// on any failure (missing / malformed / not yet synced).
    private static func loadSharedEntries() -> [Entry] {
        guard let url = sharedCacheURL,
              FileManager.default.fileExists(atPath: url.path) else { return [] }
        return decodeEntries(at: url)
    }

    /// Resolve the personal file, seeding Application Support from the bundle if
    /// needed, then decode it. Returns `[]` on any failure.
    private static func loadPersonalEntries() -> [Entry] {
        let fm = FileManager.default

        guard let supportURL = applicationSupportURL else {
            // No Application Support — fall back to reading the bundle directly.
            return decodeEntries(at: bundledSeedURL)
        }

        if !fm.fileExists(atPath: supportURL.path) {
            // A new user who did not ask for the dojo terms starts empty.
            guard seedEnabled else { return [] }
            seedApplicationSupport(to: supportURL)
        }

        if fm.fileExists(atPath: supportURL.path) {
            return decodeEntries(at: supportURL)
        }
        // Seeding failed (e.g. no bundle resource) — last resort: read the bundle.
        return decodeEntries(at: bundledSeedURL)
    }

    /// Mirrors `FirstRunPolicy.vocabularySeedKey` (kept as a literal so this
    /// file still compiles alone in the unit tests). Unset means seed.
    private static var seedEnabled: Bool {
        let key = "com.inputsa.vocabularySeed"
        return UserDefaults.standard.object(forKey: key) == nil ? true : UserDefaults.standard.bool(forKey: key)
    }

    /// The setup guide's "add the dojo terms" choice: merge the bundled terms
    /// into the personal list, keeping every existing entry. Returns how many
    /// were added, or nil when the list could not be saved.
    @discardableResult
    func addBundledTerms() -> Int? {
        let seed = Self.decodeEntries(at: Self.bundledSeedURL)
        let existing = Set(_personal.map(Self.dedupKey))
        let additions = seed.filter { !existing.contains(Self.dedupKey($0)) }
        guard !additions.isEmpty else { return 0 }
        return save(_personal + additions) ? additions.count : nil
    }

    /// Copy the bundled seed into Application Support, creating the directory.
    private static func seedApplicationSupport(to supportURL: URL) {
        let fm = FileManager.default
        guard let seedURL = bundledSeedURL else {
            NSLog("[InputSa] DojoCorrectionTable: bundled seed not found — corrections disabled")
            return
        }
        do {
            try fm.createDirectory(
                at: supportURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fm.copyItem(at: seedURL, to: supportURL)
            NSLog("[InputSa] DojoCorrectionTable: seeded %@", supportURL.path)
        } catch {
            NSLog("[InputSa] DojoCorrectionTable: seed copy failed — \(error)")
        }
    }

    private static func decodeEntries(at url: URL?) -> [Entry] {
        guard let url,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(CorrectionFile.self, from: data)
        else {
            NSLog("[InputSa] DojoCorrectionTable: load/parse failed — empty table (no correction)")
            return []
        }
        return decoded.entries
    }
}
