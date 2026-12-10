import AppKit

/// Windowless self-test: `PstscAgent --self-test`.
///
/// Covers paths that would crash or misbehave on a user's Mac but that the compiler can't catch.
/// Opens no windows on screen, takes no focus, connects to nothing and leaves user data as it was,
/// so it can run at any time. Translation coverage is checked at build time instead, by
/// scripts/check-localization.py, since a running app can't switch its interface language.
enum SelfTest {
    static func run() {
        var failures: [String] = []

        // 1. The connect window must build and lay out.
        let controller = ConnectWindowController()
        if let window = controller.window {
            window.contentView?.layoutSubtreeIfNeeded()
        } else {
            failures.append("the connect window was not created")
        }

        // 2. Localized lookups must return text.
        if L("Connect").isEmpty { failures.append("localization lookup returned empty text") }

        // 3. The first-run guide must build.
        let firstRun = FirstRunWindowController()
        if firstRun.window?.contentView?.subviews.isEmpty ?? true {
            failures.append("the first-run guide is empty")
        }

        // 4. The launcher folders of earlier builds (Pstsc 앱, kkguai) must move to ~/Applications/remoteapps/.
        //    Done in a temporary folder; the user's real Launchpad folder is never touched.
        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("remoteapps-mig-\(UUID().uuidString)", isDirectory: true)
            let legacy = root.appendingPathComponent("Applications/Pstsc 앱", isDirectory: true)
            try? fm.createDirectory(at: legacy.appendingPathComponent("Notepad.app"), withIntermediateDirectories: true)
            try? fm.createDirectory(at: legacy.appendingPathComponent("Calculator.app"), withIntermediateDirectories: true)

            LauncherController.migrateLegacyFolder(in: root)

            let target = root.appendingPathComponent("Applications/remoteapps", isDirectory: true)
            if fm.fileExists(atPath: legacy.path) {
                failures.append("the old folder still exists after migration")
            }
            let moved = (try? fm.contentsOfDirectory(atPath: target.path)) ?? []
            if moved.count != 2 {
                failures.append("expected 2 launchers after migration, found \(moved.count)")
            }

            // When both folders exist, the old launchers are added and the new ones are kept.
            try? fm.createDirectory(at: legacy.appendingPathComponent("OldOnly.app"), withIntermediateDirectories: true)
            try? fm.createDirectory(at: target.appendingPathComponent("NewOnly.app"), withIntermediateDirectories: true)
            LauncherController.migrateLegacyFolder(in: root)
            let merged = Set((try? fm.contentsOfDirectory(atPath: target.path)) ?? [])
            if !merged.contains("OldOnly.app") || !merged.contains("NewOnly.app") || fm.fileExists(atPath: legacy.path) {
                failures.append("merging migration went wrong: \(merged.sorted())")
            }

            // The kkguai-era folder merges the same way.
            let kkguai = root.appendingPathComponent("Applications/kkguai", isDirectory: true)
            try? fm.createDirectory(at: kkguai.appendingPathComponent("Paint.app"), withIntermediateDirectories: true)
            LauncherController.migrateLegacyFolder(in: root)
            if !fm.fileExists(atPath: target.appendingPathComponent("Paint.app").path) || fm.fileExists(atPath: kkguai.path) {
                failures.append("the kkguai launcher folder was not merged")
            }
            try? fm.removeItem(at: root)
        }

        // 5. Search: substrings, full pinyin and pinyin initials match; English names are not split into initials.
        let searches: [(String, String, Int?)] = [
            ("记事本", "记事本", 0),      // prefix
            ("计算器", "算", 1),          // substring
            ("记事本", "jishiben", 2),    // full pinyin
            ("记事本", "jsb", 3),         // pinyin initials
            ("Google Chrome", "chrome", 1),
            ("Google Chrome", "gc", nil), // no initials for English
            ("记事本", "xyz", nil),
        ]
        for (name, query, want) in searches {
            let got = SearchMatcher.score(name: name, query: query)
            if got != want {
                failures.append("search \(name)/\(query): expected \(String(describing: want)), got \(String(describing: got))")
            }
        }

        // 6. Every disconnect reason has its own non-empty explanation.
        var seen: [String] = []
        for reason in [RDPSession.DropReason.network, .credentials, .loggedOff, .remoteEnded, .cancelled] {
            let text = DropExplanation.text(for: reason)
            if text.isEmpty { failures.append("disconnect reason \(reason) has no explanation") }
            if seen.contains(text) { failures.append("disconnect reason \(reason) shares its text with another reason") }
            seen.append(text)
        }

        // 7. Off-screen windows are pulled back into view; windows already on screen stay put.
        if let screen = NSScreen.screens.first {
            let far = NSRect(x: screen.frame.maxX + 5000, y: screen.frame.maxY + 5000, width: 800, height: 600)
            let fixed = WindowLayoutStore.pullIntoView(far)
            // It goes to the nearest display, which need not be the first one.
            if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(fixed) }) {
                failures.append("an off-screen window was not pulled back: \(fixed)")
            }
            let inside = NSRect(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.minY + 40,
                                width: 600, height: 400)
            if WindowLayoutStore.pullIntoView(inside) != inside {
                failures.append("an on-screen window was moved")
            }
        }

        // 8. Last session: restored for the same host, not for another host, gone once cleared.
        let store = UserDefaults.standard
        let savedWorkspaces = store.data(forKey: "workspaces")
        let savedSession = store.data(forKey: "lastSession")
        defer {
            if let savedWorkspaces { store.set(savedWorkspaces, forKey: "workspaces") } else { store.removeObject(forKey: "workspaces") }
            if let savedSession { store.set(savedSession, forKey: "lastSession") } else { store.removeObject(forKey: "lastSession") }
        }
        WorkspaceStore.rememberLastSession(host: "192.168.1.20", appIDs: ["a", "b"])
        if WorkspaceStore.lastSession(for: "192.168.1.20") != ["a", "b"] {
            failures.append("the last session was not saved")
        }
        if WorkspaceStore.lastSession(for: "10.0.0.9") != nil {
            failures.append("a different PC must not restore the previous PC's programs")
        }
        WorkspaceStore.rememberLastSession(host: "192.168.1.20", appIDs: [])
        if WorkspaceStore.lastSession(for: "192.168.1.20") != nil {
            failures.append("the last session is still there after clearing it")
        }

        // 9. Diagnostics must tell whether the Mac itself is online ("unknown" makes the report useless).
        let network = NetworkState.summary()
        if network == "unknown" {
            failures.append("could not determine the network state")
        }

        if failures.isEmpty {
            print("self-test OK: connect window, first-run guide, launcher migration, \(searches.count) searches, 5 disconnect explanations, window pull-back, last session, network \(network)")
        } else {
            for failure in failures { FileHandle.standardError.write(Data(("self-test FAIL: " + failure + "\n").utf8)) }
            exit(1)
        }
    }
}
