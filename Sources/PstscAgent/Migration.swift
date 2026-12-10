import Foundation

/// Carries data over from the names this app shipped under before: Pstsc (com.pstsc.agent) and
/// kkguai. Runs once at launch before anything reads settings; every step skips itself when
/// there is nothing to move, so running it again is harmless.
enum Migration {
    static let legacyBundleID = "com.pstsc.agent"
    private static let doneKey = "migratedFromPstsc"

    static func run() {
        migrateDefaults()
        migrateSupportFolder()
        SavedPCStore.migrate()
    }

    /// Settings lived in the com.pstsc.agent defaults domain (saved PCs, window layouts, options).
    private static func migrateDefaults() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        if Bundle.main.bundleIdentifier != legacyBundleID,
           let old = defaults.persistentDomain(forName: legacyBundleID) {
            for (key, value) in old where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set(true, forKey: doneKey)
    }

    /// ~/Library/Application Support/Pstsc → …/remoteapps (Start menu catalog, icons, shared folder).
    private static func migrateSupportFolder() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let old = base.appendingPathComponent("Pstsc", isDirectory: true)
        let new = AppCatalog.supportFolder
        guard ProcessInfo.processInfo.environment["REMOTEAPPS_SUPPORT"] == nil,
              fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) else { return }
        try? fm.moveItem(at: old, to: new)
        // The old lock file came along; it is recreated (and locked) right after this.
        try? fm.removeItem(at: new.appendingPathComponent("agent.lock"))
    }
}
