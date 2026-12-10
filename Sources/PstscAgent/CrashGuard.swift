import Foundation

/// Crash recovery. People keep this open all day as a work tool; after a crash they would have to
/// reopen it, reconnect and rearrange windows. Two things happen here:
///
/// 1. A `running` marker detects that the last run didn't quit cleanly, and the next launch logs it.
/// 2. A fatal signal relaunches the app (at most 3 times in 10 minutes, so a crash loop can't spin).
///
/// Signal handlers may only make async-signal-safe calls; Swift String/Date/Array are not. So every
/// decision is made when the handler is installed, and the handler only calls setenv/posix_spawn/_exit.
enum CrashGuard {
    private static var relaunches = 0
    private static let maxRelaunches = 3

    private static var folder: URL { AppCatalog.supportFolder }
    private static var markerURL: URL { folder.appendingPathComponent("running") }

    /// Call once at launch. Returns whether the last run ended abnormally.
    @discardableResult
    static func begin() -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let crashedLastTime = fm.fileExists(atPath: markerURL.path)
        try? Data("\(getpid())".utf8).write(to: markerURL)
        if crashedLastTime {
            FileHandle.standardError.write(Data("[remoteapps] the last run did not quit cleanly (possibly a crash)\n".utf8))
        }
        // The relaunch count is passed to the next process in an environment variable.
        if let raw = ProcessInfo.processInfo.environment["REMOTEAPPS_RELAUNCH_COUNT"],
           let n = Int(raw) { relaunches = n }
        installHandlers()
        return crashedLastTime
    }

    /// Call on a clean quit; clears the marker.
    static func endCleanly() {
        try? FileManager.default.removeItem(at: markerURL)
    }

    // The handler only reads these: computed at install time, never allocated afterwards.
    nonisolated(unsafe) private static var openPath: UnsafeMutablePointer<CChar>?
    nonisolated(unsafe) private static var flagN: UnsafeMutablePointer<CChar>?
    nonisolated(unsafe) private static var appPath: UnsafeMutablePointer<CChar>?
    nonisolated(unsafe) private static var canRelaunch = false
    nonisolated(unsafe) private static var nextCount = "1"

    private static func installHandlers() {
        let bundle = Bundle.main.bundlePath
        // Only a real .app can relaunch with open -n; a bare `swift run` binary has no bundle.
        canRelaunch = bundle.hasSuffix(".app") && FileManager.default.fileExists(atPath: "/usr/bin/open")
        guard canRelaunch else { return }
        openPath = strdup("/usr/bin/open")
        flagN = strdup("-n")
        appPath = strdup(bundle)
        nextCount = String(relaunches + 1)
        for sig in [SIGTRAP, SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE] {
            signal(sig, remoteappsFatalSignal)
        }
    }

    /// Async-signal-safe only. The setenv strings are static buffers prepared at install time.
    fileprivate static func handleFatalSignal(_ sig: Int32) {
        guard canRelaunch, relaunches < maxRelaunches,
              let openPath, let flagN, let appPath else { _exit(1) }
        _ = setenv("REMOTEAPPS_RELAUNCH_COUNT", nextCount, 1)
        var args: [UnsafeMutablePointer<CChar>?] = [openPath, flagN, appPath, nil]
        var pid = pid_t()
        _ = posix_spawn(&pid, openPath, nil, nil, &args, environ)
        _exit(1)
    }
}

/// C function pointers can't capture context, so this goes through a global entry point.
private func remoteappsFatalSignal(_ sig: Int32) {
    CrashGuard.handleFatalSignal(sig)
}
