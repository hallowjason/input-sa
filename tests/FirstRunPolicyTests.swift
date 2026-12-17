import Foundation

// Fresh vs existing installs: the guide and the personal-feature defaults.
var passed = 0
var failed = 0
func check(_ label: String, _ cond: Bool) {
    if cond { passed += 1 } else { failed += 1; print("FAIL: \(label)") }
}
func suite() -> UserDefaults { UserDefaults(suiteName: "first-run-tests-\(UUID().uuidString)")! }

@main
struct FirstRunPolicyTests {
    static func main() {
        typealias P = FirstRunPolicy

        // Nothing on this Mac: guide, dojo terms and community sync off.
        let fresh = suite()
        let first = P.prepare(fresh, supportFolderExists: false)
        check("fresh install shows the guide", first == .freshInstall && first.showsGuide)
        check("fresh install: no dojo seed", !P.isVocabularySeedEnabled(fresh))
        check("fresh install: no community sync", !P.isSharedVocabularyEnabled(fresh))
        // Stores have now created the folder; quitting mid-guide must resume it.
        check("unfinished guide resumes", P.prepare(fresh, supportFolderExists: true) == .guidePending)
        P.markCompleted(fresh)
        check("finished guide stays closed", P.prepare(fresh, supportFolderExists: true) == .alreadySetUp)
        check("finishing keeps the choices", !P.isVocabularySeedEnabled(fresh) && !P.isSharedVocabularyEnabled(fresh))

        // Upgrading from 3.2 with saved preferences only.
        let upgraded = suite()
        upgraded.set("whisper", forKey: "com.inputsa.voiceProvider")
        let migrated = P.prepare(upgraded, supportFolderExists: false)
        check("existing preferences: no guide", migrated == .existingInstallMigrated && !migrated.showsGuide)
        check("existing install keeps community sync", P.isSharedVocabularyEnabled(upgraded))
        check("existing install keeps the seed rule", P.isVocabularySeedEnabled(upgraded))
        check("migration runs once", P.prepare(upgraded, supportFolderExists: false) == .alreadySetUp)

        // Upgrading with only the data folder (no saved preference yet).
        let folderOnly = suite()
        check("existing data folder: no guide", P.prepare(folderOnly, supportFolderExists: true) == .existingInstallMigrated)

        // An unrelated key does not count as an existing install.
        let other = suite()
        other.set(true, forKey: "jp.naver.line.mac")
        check("unrelated key is not an install", P.prepare(other, supportFolderExists: false) == .freshInstall)

        print("\n\(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
