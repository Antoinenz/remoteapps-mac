import AppKit

/// AppKit drops key-up events while Command is held; the remote side needs them to release keys.
final class PstscApplication: NSApplication {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyUp, event.modifierFlags.contains(.command), let keyWindow,
           keyWindow.firstResponder is RemoteContentView {
            keyWindow.sendEvent(event)
            return
        }
        super.sendEvent(event)
    }
}

/// Two agents logged in as the same user keep taking the remote session from each other
/// (ERRINFO_RPC_INITIATED_DISCONNECT), so only one may run. The lock is released when the process exits.
private func acquireSingleInstanceLock() -> Bool {
    try? FileManager.default.createDirectory(at: AppCatalog.supportFolder, withIntermediateDirectories: true)
    // The lock lives in the support folder too, so an isolated instance (REMOTEAPPS_SUPPORT) never shares it.
    let path = AppCatalog.supportFolder.appendingPathComponent("agent.lock").path
    let fd = open(path, O_CREAT | O_RDWR, 0o600)
    return fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0
}

/// `PstscAgent --self-test`: no windows, no connection; only the paths that would break on a user's Mac
/// but that the compiler can't catch. See SelfTest.swift.
if CommandLine.arguments.contains("--self-test") {
    SelfTest.run()
    exit(0)
}

// Settings, data and the launcher folder of earlier builds (Pstsc, kkguai), before anything reads them.
Migration.run()

guard acquireSingleInstanceLock() else {
    FileHandle.standardError.write(Data("[pstsc] remoteapps is already running; quit the other instance first.\n".utf8))
    exit(1)
}

// Relaunch after a crash. Installed before AppKit starts, so crashes during launch are caught too.
CrashGuard.begin()

// FreeRDP's own log names the remote PC, account and address; keep it off unless asked for
// (e.g. WLOG_LEVEL=INFO when debugging).
setenv("WLOG_LEVEL", "OFF", 0)

let app = PstscApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
