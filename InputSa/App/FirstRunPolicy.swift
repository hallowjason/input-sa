import Foundation

/// Decides, once per launch and before any store touches disk, whether this is
/// a brand-new install (show the setup guide, start with personal features off)
/// or an existing one (keep every behaviour exactly as it was).
///
/// A new "setup done" flag alone cannot tell the two apart — it is missing for
/// everyone upgrading from 3.2 — so an existing install is recognised by state
/// it already left behind: the Application Support folder or any saved
/// `com.inputsa.*` preference.
enum FirstRunPolicy {
    /// Set once the guide is finished or skipped, or on an existing install.
    static let completedKey = "com.inputsa.onboarding.completed"
    /// Set on a fresh install's first launch, so quitting mid-guide resumes it
    /// instead of being mistaken for an existing install next time.
    static let startedKey = "com.inputsa.onboarding.started"
    /// Pull the community (dojo) vocabulary at launch. Unset means off.
    static let sharedVocabularyKey = "com.inputsa.sharedVocabulary"
    /// Seed the personal vocabulary from the bundled dojo terms when its file
    /// is missing. Unset means on, which is the 3.2 behaviour.
    static let vocabularySeedKey = "com.inputsa.vocabularySeed"

    enum Outcome: String, Equatable {
        /// Guide already done; nothing changed.
        case alreadySetUp
        /// First launch of this version on an install that was used before.
        case existingInstallMigrated
        /// Nothing on this Mac yet: show the guide.
        case freshInstall
        /// Fresh install whose guide was left unfinished: show it again.
        case guidePending

        var showsGuide: Bool { self == .freshInstall || self == .guidePending }
    }

    static func isSharedVocabularyEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: sharedVocabularyKey)
    }

    static func isVocabularySeedEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: vocabularySeedKey) == nil ? true : defaults.bool(forKey: vocabularySeedKey)
    }

    static var applicationSupportFolder: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("InputSa", isDirectory: true)
    }

    /// Call as the very first thing at launch: later stores create the
    /// Application Support folder, which would hide a fresh install.
    @discardableResult
    static func prepare(_ defaults: UserDefaults = .standard,
                        supportFolderExists: Bool? = nil) -> Outcome {
        if defaults.bool(forKey: completedKey) { return .alreadySetUp }
        if defaults.bool(forKey: startedKey) { return .guidePending }
        let folderExists = supportFolderExists ?? applicationSupportFolder.map {
            FileManager.default.fileExists(atPath: $0.path)
        } ?? false
        let hasSavedPreference = defaults.dictionaryRepresentation().keys.contains {
            $0.hasPrefix("com.inputsa.") && $0 != completedKey
        }
        if folderExists || hasSavedPreference {
            // Keep the community sync these users already had; the seed key
            // stays unset (on), the polish backup keeps its saved host.
            defaults.set(true, forKey: sharedVocabularyKey)
            defaults.set(true, forKey: completedKey)
            return .existingInstallMigrated
        }
        // New user: no dojo terms or community sync unless the guide adds them.
        defaults.set(false, forKey: vocabularySeedKey)
        defaults.set(false, forKey: sharedVocabularyKey)
        defaults.set(true, forKey: startedKey)
        return .freshInstall
    }

    static func markCompleted(_ defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: completedKey)
    }
}
