import AppKit
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, RDPSessionDelegate, NSMenuDelegate,
    UNUserNotificationCenterDelegate {
    private enum Mode {
        /// Each remote window is its own Mac window (like Parallels Coherence).
        case apps
        /// The whole remote desktop in one Mac window.
        case desktop
    }

    /// One RDPSession per connection; callbacks from an older one are ignored.
    private var session: RDPSession?
    private var windowManager: RemoteWindowManager?
    private var desktopWindow: DesktopWindowController?
    /// The whole remote screen while Windows shows a UAC prompt or the lock screen.
    private var secureDesktopWindow: SecureDesktopWindow?
    private var mode: Mode = .apps
    private var ready = false
    /// Kept in memory only, so switching modes can reconnect without asking again.
    private var credentials: Credentials?
    /// App chosen while in desktop mode; launched once the RemoteApp connection is ready.
    private var pendingLaunch: RemoteApp?
    /// Save the password in the Keychain once it is proven right (first time the session is ready).
    /// What to do with the password once this connection works (nil: keep things as they are).
    private var optionsOnSuccess: ConnectOptions?
    /// Whether these credentials ever got a working session; only then do we reconnect on our own.
    private var hasBeenReady = false
    /// Consecutive connections that logged off before the RemoteApp session ever became ready.
    /// Two in a row means the remote PC isn't set up for RemoteApp, not a transient drop.
    private var earlyLogoffs = 0
    /// Launches re-sent this connection because the server's RemoteApp shell wasn't ready yet.
    private var launchRetries = 0
    /// Connected in desktop mode only to sign the existing session out, then reconnect in app mode.
    private var signingOutForApps = false
    /// When this connection became ready; a logoff soon after still counts as a failed start.
    private var readyAt = Date.distantPast
    private var reconnectAttempts = 0
    /// Set when the user signs out of / shuts down the remote PC from the power menu: no auto-reconnect.
    private var userEndedRemoteSession = false
    private var reconnectWork: DispatchWorkItem?
    /// The display layout the current session was set up with (see DisplayScale.currentLayout).
    private var sessionDisplayLayout = DisplayScale.Layout()
    private var displayChangeWork: DispatchWorkItem?
    /// The last session was already restored; don't open it again.
    private var restoredLastSession = false
    private var connectProgressTimer: Timer?
    private var connectElapsed = 0
    private var resumingConnection = false
    /// `swift run` has no .app bundle; UNUserNotificationCenter crashes in that case.
    private var notificationsEnabled = false

    private let connectWindow = ConnectWindowController()
    private lazy var settingsWindow = SettingsWindowController()
    private let firstRunWindow = FirstRunWindowController()
    private let catalog = AppCatalog()
    private let appIcons = AppIconStore()
    private let startPrefs = StartMenuPrefs()
    private lazy var startMenu = StartMenuController(catalog: catalog, icons: appIcons, prefs: startPrefs)
    /// Groups remote windows by program and gives each program its own Dock icon.
    private lazy var programs = ProgramTracker(catalog: catalog, icons: appIcons)
    private let windowListMenu = NSMenu(title: L("Window"))
    private let workspaceMenu = NSMenu(title: L("Workspace"))
    private let appProfileMenu = NSMenu(title: L("Per-app optimization"))
    private var modeMenuItem: NSMenuItem?
    private var shareHomeItem: NSMenuItem?
    private var shareClipboardItem: NSMenuItem?
    private var loginItemItem: NSMenuItem?
    private var autoConnectItem: NSMenuItem?
    private var updateItem: NSMenuItem?
    private var updateInProgress = false
    private let launchers = LauncherController()
    /// ⌥Space opens the remote Start menu from any app; ⌥` cycles the open remote windows.
    private var launcherHotKey: GlobalHotKey?
    private var windowCycleHotKey: GlobalHotKey?
    /// Reachability of the remote PC, shown in the menu bar; drives instant recovery after a drop.
    private let watchdog = ConnectionWatchdog()
    private lazy var statusItem = StatusItemController()

    private enum Pref {
        static let shareHome = "shareHomeFolder"
        static let shareClipboard = "shareClipboard"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Diagnostics.installLogCapture()
        // Launchers from earlier builds (~/Applications/Pstsc 앱, ~/Applications/kkguai).
        LauncherController.migrateLegacyFolder()
        UserDefaults.standard.register(defaults: [Pref.shareHome: true, Pref.shareClipboard: true])
        SettingsWindowController.registerDefaults()
        buildMenus()
        connectWindow.onConnect = { [weak self] credentials, options in
            guard let self else { return }
            self.credentials = credentials
            self.optionsOnSuccess = options
            self.hasBeenReady = false
            self.earlyLogoffs = 0
            if !options.rememberPassword {
                CredentialStore.deletePassword(host: credentials.host, user: credentials.username)
                CredentialStore.setAutoConnect(false, host: credentials.host, user: credentials.username)
            }
            self.updateToggleItems()
            self.connect(mode: .apps)
        }
        connectWindow.onConnectDesktop = { [weak self] in
            guard let self, self.credentials != nil else { return }
            self.connect(mode: .desktop)
        }
        connectWindow.onSignOutAndConnect = { [weak self] in
            guard let self, self.credentials != nil else { return }
            self.signingOutForApps = true
            self.connect(mode: .desktop)
        }
        catalog.onChange = { [weak self] in
            guard let self else { return }
            self.startMenu.reload()
            self.launchers.sync(apps: self.catalog.apps)
            self.updateLoadingStatus()
        }
        catalog.onIconsChange = { [weak self] in
            guard let self else { return }
            self.startMenu.reload()
            self.launchers.sync(apps: self.catalog.apps)
            self.updateLoadingStatus()
        }
        catalog.onIconsProgress = { [weak self] in
            self?.startMenu.updateProgress()
            self?.updateLoadingStatus()
        }
        startMenu.paletteCommands = { [weak self] in self?.paletteCommands() ?? [] }
        startMenu.onLaunch = { [weak self] app in self?.launch(app) }
        startMenu.onPower = { [weak self] action in self?.perform(action) }
        setUpProgramDock()
        setUpHotKeys()
        setUpStatusItem()
        ClipboardBridge.shared.onLocalText = { [weak self] text in
            self?.session?.setClipboardText(text)
        }
        ClipboardBridge.shared.isEnabled = {
            UserDefaults.standard.bool(forKey: Pref.shareClipboard)
        }
        setUpNotifications()

        // Launchpad/Spotlight launchers ask a running Pstsc to start an app.
        DistributedNotificationCenter.default().addObserver(forName: .init("pstsc.agent.launch"), object: nil,
                                                            queue: .main) { [weak self] note in
            guard let appID = note.object as? String else { return }
            self?.launch(appID: appID)
        }
        // Fixed diagnostics request (no parameters): measure what Pstsc costs the remote PC.
        DistributedNotificationCenter.default().addObserver(forName: .init("pstsc.agent.resources"), object: nil,
                                                            queue: .main) { [weak self] _ in
            self?.runResourceReport(showResult: false)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                          queue: .main) { [weak self] _ in
            self?.reconnectAfterWake()
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.displaysChanged()
        }
        if !catalog.apps.isEmpty {
            launchers.sync(apps: catalog.apps)
        }

        // Started by a launcher while Pstsc was not running: run that app once connected.
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--launch-app"), arguments.count > flag + 1 {
            pendingLaunch = remoteApp(forID: arguments[flag + 1])
        }

        if let saved = CredentialStore.savedForAutoConnect() {
            credentials = saved
            // These worked before: if the network is not up yet (e.g. right after Mac login), keep retrying.
            hasBeenReady = true
            connect(mode: .apps)
        } else if FirstRun.needed {
            // New users see one page of setup first: without RemoteApp turned on in Windows, nothing else works.
            firstRunWindow.onStart = { [weak self] in
                UserDefaults.standard.set(true, forKey: FirstRun.completedKey)
                self?.connectWindow.showWindow(nil)
                NSApp.activate()
            }
            firstRunWindow.onSkip = { [weak self] in
                self?.connectWindow.showWindow(nil)
                NSApp.activate()
            }
            firstRunWindow.showWindow(nil)
            NSApp.activate()
        } else {
            connectWindow.showWindow(nil)
            NSApp.activate()
        }
    }

    private func remoteApp(forID appID: String) -> RemoteApp {
        catalog.apps.first { $0.appID == appID } ?? RemoteApp(name: appID, appID: appID)
    }

    private func launch(appID: String) {
        launch(remoteApp(forID: appID))
    }

    // MARK: Global hotkeys

    private func setUpHotKeys() {
        // ⌥Space: the remote Start menu, from any app, without touching the Dock.
        launcherHotKey = GlobalHotKey(keyCode: GlobalHotKey.spaceKey,
                                      carbonModifiers: GlobalHotKey.option) { [weak self] in
            self?.showLauncher()
        }
        // ⌥`: jump between the remote windows that are open right now.
        windowCycleHotKey = GlobalHotKey(keyCode: GlobalHotKey.graveKey,
                                         carbonModifiers: GlobalHotKey.option) { [weak self] in
            self?.cycleRemoteWindows()
        }
    }

    // MARK: Workspaces

    private func runningAppIDs() -> [String] {
        programs.programs.values
            .filter { !$0.windowIds.isEmpty }
            .compactMap(\.appID)
    }

    @objc private func saveWorkspace() {
        let ids = runningAppIDs()
        guard !ids.isEmpty, let host = credentials?.host else {
            showSimpleAlert(L("No apps are running now."), "")
            return
        }
        let alert = NSAlert()
        alert.messageText = L("Save Workspace")
        alert.informativeText = L("Saves the %d apps that are running now under this name.", ids.count)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = L("Name")
        alert.accessoryView = field
        alert.addButton(withTitle: L("Save"))
        alert.addButton(withTitle: L("Cancel"))
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            WorkspaceStore.save(Workspace(name: name, host: host, appIDs: ids))
        }
        if let window = NSApp.keyWindow ?? connectWindow.window {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    @objc private func openWorkspace(_ sender: NSMenuItem) {
        guard let workspace = sender.representedObject as? Workspace else { return }
        guard mode == .apps, ready else {
            showSimpleAlert(L("Open it once connected."), "")
            return
        }
        for appID in workspace.appIDs {
            launch(remoteApp(forID: appID))
        }
    }

    /// Actions and open windows offered by ⌥Space in addition to Start-menu apps.
    private func paletteCommands() -> [StartMenuController.PaletteCommand] {
        var commands: [StartMenuController.PaletteCommand] = []
        for window in windowManager?.appWindows ?? [] where window.isVisible && !window.info.isPopup {
            let title = window.info.title.isEmpty ? L("(Untitled)") : window.info.title
            commands.append(.init(title: title) { [weak self] in
                self?.windowManager?.bringToFront(window)
            })
        }
        commands.append(.init(title: mode == .apps ? L("Show Windows Desktop") : L("Back to App Window Mode")) {
            [weak self] in self?.toggleMode()
        })
        if session != nil || reconnectWork != nil {
            commands.append(.init(title: L("Disconnect")) { [weak self] in self?.disconnect() })
        }
        if credentials != nil {
            commands.append(.init(title: L("Reconnect Now")) { [weak self] in self?.reconnectNow() })
        }
        for workspace in WorkspaceStore.workspaces(for: credentials?.host ?? "") {
            commands.append(.init(title: L("Workspace: %@", workspace.name)) { [weak self] in
                guard let self else { return }
                guard self.mode == .apps, self.ready else { return }
                for appID in workspace.appIDs { self.launch(self.remoteApp(forID: appID)) }
            })
        }
        commands.append(.init(title: L("Save Diagnostics…")) { [weak self] in self?.saveDiagnostics() })
        commands.append(.init(title: L("Report an Issue…")) { [weak self] in self?.reportIssue() })
        commands.append(.init(title: L("Check for Updates…")) { [weak self] in self?.checkForUpdates() })
        return commands
    }

    @objc private func toggleShareClipboard() {
        let defaults = UserDefaults.standard
        defaults.set(!defaults.bool(forKey: Pref.shareClipboard), forKey: Pref.shareClipboard)
        updateToggleItems()
    }

    /// A remote window picked in the menu bar: bring it forward here and activate it on the Windows side too.
    @objc private func focusRemoteWindow(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? NSNumber,
              let window = windowManager?.windows[number.uint32Value] else { return }
        NSApp.activate(ignoringOtherApps: true)
        windowManager?.bringToFront(window)
    }

    @objc private func showLauncher() {
        NSApp.activate(ignoringOtherApps: true)
        if mode == .apps, ready {
            startMenu.present()
        } else if connectWindow.window?.isVisible != true {
            showConnectWindow()
        }
    }

    @objc private func cycleRemoteWindows() {
        guard mode == .apps, let manager = windowManager else { return }
        let open = manager.windows.values
            .filter { !$0.info.isPopup && $0.hasBeenShown && $0.isVisible }
            .sorted { $0.info.title.localizedStandardCompare($1.info.title) == .orderedAscending }
        guard !open.isEmpty else { return }
        let current = NSApp.keyWindow.flatMap { key in open.firstIndex { $0 === key } }
        let next = open[((current ?? -1) + 1) % open.count]
        NSApp.activate(ignoringOtherApps: true)
        manager.bringToFront(next)
    }

    // MARK: Menu bar status

    private func setUpStatusItem() {
        statusItem.menuBuilder = { [weak self] in self?.statusMenu() ?? NSMenu() }
        watchdog.onChange = { [weak self] state in
            guard let self else { return }
            self.statusItem.update(state: state, connected: self.ready)
        }
        watchdog.onRecovered = { [weak self] in self?.recoverImmediately() }
    }

    private func refreshStatusItem() {
        statusItem.update(state: watchdog.state, connected: ready)
    }

    private func statusMenu() -> NSMenu {
        let menu = NSMenu()
        let header = NSMenuItem(title: statusText(), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        let start = menu.addItem(withTitle: L("Open Start Menu (⌥Space)"),
                                 action: #selector(showLauncher), keyEquivalent: "")
        start.target = self
        let retry = menu.addItem(withTitle: L("Reconnect Now"), action: #selector(reconnectNow), keyEquivalent: "")
        retry.target = self
        retry.isEnabled = credentials != nil
        let cut = menu.addItem(withTitle: L("Disconnect"), action: #selector(disconnect), keyEquivalent: "")
        cut.target = self
        cut.isEnabled = session != nil || reconnectWork != nil

        // List running programs so they can be switched to or closed without opening the main window.
        let openWindows = (windowManager?.appWindows ?? []).filter { $0.isVisible && !$0.info.isPopup }
        if !openWindows.isEmpty {
            menu.addItem(.separator())
            let headerItem = NSMenuItem(title: L("Open remote windows"), action: nil, keyEquivalent: "")
            headerItem.isEnabled = false
            menu.addItem(headerItem)
            for window in openWindows.prefix(10) {
                let title = window.info.title.isEmpty ? L("(Untitled)") : window.info.title
                let item = menu.addItem(withTitle: title, action: #selector(focusRemoteWindow(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = NSNumber(value: window.info.id)
            }
        }
        menu.addItem(.separator())
        let open = menu.addItem(withTitle: L("Open remoteapps"), action: #selector(showConnectWindow), keyEquivalent: "")
        open.target = self
        let quit = menu.addItem(withTitle: L("Quit remoteapps"), action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q")
        quit.target = NSApp
        return menu
    }

    private func statusText() -> String {
        switch watchdog.state {
        case .reachable(let ms):
            return ready ? L("Connected · %d ms", ms) : L("Remote PC reachable · %d ms", ms)
        case .checking:
            return L("Checking the remote PC…")
        case .unreachable:
            return L("Can't reach the remote PC")
        case .idle:
            return credentials == nil ? L("Not connected") : L("Waiting")
        }
    }

    /// The PC answers again while a reconnect is pending: skip the remaining backoff.
    private func recoverImmediately() {
        guard session == nil, reconnectWork != nil, credentials != nil, hasBeenReady,
              !userEndedRemoteSession else { return }
        FileHandle.standardError.write(Data("[pstsc] remote PC is back, reconnecting now\n".utf8))
        stopReconnecting()
        connect(mode: mode, resuming: true)
    }

    // MARK: Notifications

    private func setUpNotifications() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        notificationsEnabled = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Balloon tips from remote tray icons appear as Mac notifications.
    func session(_ session: RDPSession, trayBalloonFrom windowId: UInt32, iconId: UInt32, title: String, text: String) {
        guard session === self.session, notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title.isEmpty ? "Windows" : title
        content.body = text
        content.sound = .default
        content.userInfo = ["windowId": Int(windowId), "iconId": Int(iconId)]
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Clicking the notification is the same as clicking the balloon on Windows.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let windowId = info["windowId"] as? Int, let iconId = info["iconId"] as? Int, let session {
            NSApp.activate()
            session.clickTrayBalloon(windowId: UInt32(windowId), iconId: UInt32(iconId))
            if let program = programs.program(forWindow: UInt32(windowId)) {
                windowManager?.bringToFront(windowIds: program.windowIds)
            }
        }
        completionHandler()
    }

    // MARK: Reconnecting

    /// Network drop or the PC went away: try again with growing pauses until it works.
    private func scheduleReconnect() {
        reconnectWork?.cancel()
        let delays: [TimeInterval] = [2, 5, 10, 20, 30]
        let delay = reconnectAttempts < delays.count ? delays[reconnectAttempts] : 60
        reconnectAttempts += 1
        NSApp.dockTile.badgeLabel = "↻"
        // Show the wait in the menu bar and the connect window, so the user knows whether to step in.
        statusItem.update(state: watchdog.state, connected: false)
        connectWindow.setBusy(true, status: DropExplanation.retryText(seconds: Int(delay), attempt: reconnectAttempts))
        FileHandle.standardError.write(Data("[pstsc] reconnecting in \(Int(delay))s (attempt \(reconnectAttempts))\n".utf8))
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.credentials != nil, self.session == nil else { return }
            self.reconnectWork = nil
            self.connect(mode: self.mode, resuming: true)
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func stopReconnecting() {
        reconnectWork?.cancel()
        reconnectWork = nil
        reconnectAttempts = 0
        NSApp.dockTile.badgeLabel = nil
    }

    /// After sleep the old TCP connection is usually dead without FreeRDP noticing yet.
    private func reconnectAfterWake() {
        guard credentials != nil, hasBeenReady, session != nil || reconnectWork != nil else { return }
        FileHandle.standardError.write(Data("[pstsc] woke from sleep, reconnecting\n".utf8))
        stopReconnecting()
        tearDownSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.session == nil, self.credentials != nil else { return }
            self.connect(mode: self.mode)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Remember the programs still open, to reopen them next time this PC is connected.
        if let host = credentials?.host {
            WorkspaceStore.rememberLastSession(host: host, appIDs: runningAppIDs())
        }
        watchdog.stop()
        session?.disconnect()
        programs.reset()
        CrashGuard.endCleanly()
    }

    private func setUpProgramDock() {
        programs.windowTitles = { [weak self] program in
            program.windowIds.compactMap { self?.windowManager?.windows[$0] }
                .filter { !$0.info.isPopup && $0.hasBeenShown }
                .sorted { $0.info.title < $1.info.title }
                .map { ($0.remoteId, $0.info.title) }
        }
        programs.isPresent = { [weak self] id in self?.windowManager?.isPresent(id) ?? false }
        programs.onActivate = { [weak self] program, explicit in
            guard let self else { return }
            let shown = self.windowManager?.bringToFront(windowIds: program.windowIds) ?? false
            // Only in the tray: starting it again makes Windows programs show their main window.
            if !shown, explicit, let appID = program.appID {
                self.launch(appID: appID)
            }
        }
        programs.onClose = { [weak self] program in
            guard let self, let session = self.session, let manager = self.windowManager else { return }
            for id in program.windowIds {
                guard let window = manager.windows[id], window.info.ownerId == 0, !window.info.isPopup else { continue }
                session.command(windowId: id, RDPSession.commandClose)
            }
        }
        programs.onFocusWindow = { [weak self] id in
            guard let window = self?.windowManager?.windows[id] else { return }
            self?.windowManager?.bringToFront(window)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillResignActive(_ notification: Notification) {
        KeyboardBridge.shared.releaseAll()
    }

    /// Clicking the Dock icon opens the Windows Start panel, like Parallels' Windows button.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openWindowsStart()
        return false
    }

    /// Like Parallels' Windows Dock icon: opens the Start menu. In app mode that is our Windows 11
    /// look-alike (RemoteApp never shows the real one); in desktop mode the real one.
    @objc private func openWindowsStart() {
        guard let session else {
            showConnectWindow()
            return
        }
        if mode == .desktop {
            NSApp.activate()
            desktopWindow?.present()
            session.pressWindowsKey()
            return
        }
        startMenu.userName = credentials?.username ?? ""
        startMenu.isDesktopMode = false
        startMenu.toggle()
    }

    private func perform(_ action: StartMenuController.PowerAction) {
        switch action {
        case .toggleDesktop:
            toggleMode()
        case .disconnect:
            disconnect()
        case .signOut:
            confirmRemote(L("Sign out of the remote PC?"), detail: L("All open remote programs will close."),
                          program: #"C:\Windows\System32\logoff.exe"#, arguments: "", staysDisconnected: true)
        case .restart:
            confirmRemote(L("Restart the remote PC?"), detail: L("All open remote programs will close and the connection will end."),
                          program: #"C:\Windows\System32\shutdown.exe"#, arguments: "/r /t 0")
        case .shutDown:
            confirmRemote(L("Shut down the remote PC?"), detail: L("You won't be able to connect until it is turned on again."),
                          program: #"C:\Windows\System32\shutdown.exe"#, arguments: "/s /t 0", staysDisconnected: true)
        }
    }

    private func confirmRemote(_ question: String, detail: String, program: String, arguments: String,
                               staysDisconnected: Bool = false) {
        guard let session, ready else { return }
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = detail
        alert.addButton(withTitle: L("OK"))
        alert.addButton(withTitle: L("Cancel"))
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        userEndedRemoteSession = staysDisconnected
        session.launch(program: program, arguments: arguments)
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        guard session != nil else {
            if reconnectWork != nil {
                menu.addItem(withTitle: L("Reconnecting… (Cancel)"), action: #selector(disconnect), keyEquivalent: "")
            }
            menu.addItem(withTitle: L("Connect to Remote PC…"), action: #selector(showConnectWindow), keyEquivalent: "")
            return menu
        }
        menu.addItem(withTitle: L("Windows Start"), action: #selector(openWindowsStart), keyEquivalent: "")
        menu.addItem(withTitle: mode == .apps ? L("Show Windows Desktop") : L("Back to App Window Mode"),
                     action: #selector(toggleMode), keyEquivalent: "")
        menu.addItem(withTitle: L("Connect to Another PC…"), action: #selector(connectToAnotherPC), keyEquivalent: "")
        if let windows = windowManager?.appWindows, !windows.isEmpty {
            menu.addItem(.separator())
            for window in windows {
                let item = NSMenuItem(title: window.info.title.isEmpty ? L("(Untitled)") : window.info.title,
                                      action: #selector(showRemoteWindow(_:)), keyEquivalent: "")
                item.representedObject = window
                menu.addItem(item)
            }
        }
        return menu
    }

    // MARK: Connection

    private func connect(mode newMode: Mode, resuming: Bool = false) {
        guard let credentials, let screen = NSScreen.screens.first else { return }
        watchdog.start(host: credentials.host)
        tearDownSession()
        // Switch the Start menu to this PC: show its cached apps (or none), never the last PC's.
        // A reconnect keeps the loading percent; a new attempt starts it over.
        catalog.beginConnection(host: credentials.host, resetProgress: !resuming)
        self.resumingConnection = resuming
        // Leaving desktop mode for apps (e.g. closing the desktop window) ends a pending sign-out.
        if newMode == .apps { signingOutForApps = false }
        mode = newMode
        startMenu.isDesktopMode = (newMode == .desktop)
        ready = false
        launchRetries = 0

        let session = RDPSession()
        session.delegate = self
        secureDesktopWindow?.dismiss()
        secureDesktopWindow = nil
        session.onDesktopMonitoredChanged = { [weak self, weak session] monitored in
            guard let self, let session, session === self.session, self.mode == .apps else { return }
            if monitored {
                self.secureDesktopWindow?.dismiss()
            } else {
                let window = self.secureDesktopWindow ?? SecureDesktopWindow(session: session)
                self.secureDesktopWindow = window
                window.present()
            }
        }
        self.session = session

        var options: RDPSession.Options
        switch newMode {
        case .apps:
            // The remote desktop mirrors the primary screen; windows may maximize into its visible part.
            // Retina: run the session at 2x pixels so text is sharp, and map back to points on screen.
            // Standard resolution sends a quarter of the pixels: blurrier, but faster.
            let sharp = UserDefaults.standard.bool(forKey: SettingsWindowController.Key.sharpText)
            let scale = sharp ? screen.backingScaleFactor : 1
            DisplayScale.value = scale
            DisplayScale.primaryFrame = screen.frame
            sessionDisplayLayout = DisplayScale.currentLayout()
            let frame = screen.frame
            let visible = screen.visibleFrame
            let workArea = CGRect(x: (visible.minX - frame.minX) * scale,
                                  y: (frame.maxY - visible.maxY) * scale,
                                  width: visible.width * scale, height: visible.height * scale)
            // Every Mac display in Windows coordinates (top-left origin, primary at 0,0) so remote
            // windows can be dragged between displays.
            let monitors = NSScreen.screens.map { s in
                CGRect(x: (s.frame.minX - frame.minX) * scale, y: (frame.maxY - s.frame.maxY) * scale,
                       width: s.frame.width * scale, height: s.frame.height * scale)
            }
            let bounds = monitors.reduce(CGRect.null) { $0.union($1) }
            options = RDPSession.Options(host: credentials.host, username: credentials.username,
                                         password: credentials.password, desktopSize: bounds.size, workArea: workArea)
            options.monitors = monitors
            options.displayScale = UInt32(scale)
            options.remoteApp = true
            // First program: the hidden helper that exports the Start menu and keeps the session alive.
            AppCatalog.prepareHelper()
            options.program = AppCatalog.helperProgram
            options.programArguments = AppCatalog.helperArguments
            let manager = RemoteWindowManager(session: session, host: credentials.host)
            manager.onFirstShown = { [weak self, weak session] window in
                guard let self, let session else { return }
                self.programs.windowShown(window, session: session)
            }
            manager.onTitleChanged = { [weak self] id, title in self?.programs.windowTitleChanged(id, title: title) }
            manager.onRemoved = { [weak self] id in self?.programs.windowRemoved(id) }
            manager.onPresenceChanged = { [weak self] id in self?.programs.presenceChanged(id) }
            manager.profileKey = { [weak self] id in self?.programs.program(forWindow: id)?.key }
            windowManager = manager
        case .desktop:
            DisplayScale.value = screen.backingScaleFactor
            DisplayScale.primaryFrame = screen.frame
            sessionDisplayLayout = DisplayScale.currentLayout()
            let size = DesktopWindowController.desktopSize(for: screen)
            options = RDPSession.Options(host: credentials.host, username: credentials.username,
                                         password: credentials.password, desktopSize: size,
                                         workArea: CGRect(origin: .zero, size: size))
            options.displayScale = UInt32(screen.backingScaleFactor)
            options.remoteApp = false
            let desktop = DesktopWindowController(session: session, desktopSize: size)
            desktop.onClose = { [weak self] in
                // Closing the desktop window goes back to app mode rather than disconnecting.
                guard let self, self.mode == .desktop, self.desktopWindow === desktop else { return }
                self.connect(mode: .apps)
            }
            desktopWindow = desktop
        }
        options.sharedFolder = AppCatalog.sharedFolder.path
        if UserDefaults.standard.bool(forKey: Pref.shareHome) {
            // Shows up in the remote Explorer as "Mac" (\\tsclient\Mac) for exchanging files.
            options.userDriveName = "Mac"
            options.userDrivePath = FileManager.default.homeDirectoryForCurrentUser.path
        }

        startConnectProgress()
        updateModeMenuTitle()
        if !session.connect(options) {
            tearDownSession()
            connectWindow.showProblem(L("Couldn't set up the connection. Check the address format."), remedies: [])
            connectWindow.showWindow(nil)
        }
    }

    private func startConnectProgress() {
        connectProgressTimer?.invalidate()
        if !resumingConnection { connectElapsed = 0 }
        resumingConnection = false
        connectWindow.setBusy(true, status: L("Connecting… %d%%", Int32(min(90, connectElapsed * 5))))
        connectProgressTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            guard let self, self.session != nil, !self.ready else { return }
            self.connectElapsed += 1
            let percent = min(90, self.connectElapsed * 5)
            self.connectWindow.setBusy(true, status: L("Connecting… %d%%", Int32(percent)))
        }
    }

    private func stopConnectProgress() {
        connectProgressTimer?.invalidate()
        connectProgressTimer = nil
    }

    /// Hides the connect window once the Start menu is showing loading progress.
    private func updateLoadingStatus() {
        stopConnectProgress()
        guard mode == .apps, session != nil else { return }
        connectWindow.window?.orderOut(nil)
    }

    private func tearDownSession() {
        secureDesktopWindow?.dismiss()
        secureDesktopWindow = nil
        ClipboardBridge.shared.stop()
        stopConnectProgress()
        let old = session
        session = nil
        old?.delegate = nil
        old?.disconnect()
        windowManager?.removeAll()
        windowManager = nil
        programs.reset()
        if let desktop = desktopWindow {
            desktopWindow = nil
            desktop.onClose = nil
            desktop.close()
        }
    }

    @objc private func toggleMode() {
        connect(mode: mode == .apps ? .desktop : .apps)
    }

    private func launch(_ app: RemoteApp) {
        startPrefs.recordLaunch(app)
        if mode == .apps, ready, let session {
            session.launch(appID: app.appID)
        } else {
            pendingLaunch = app
            if credentials == nil {
                showConnectWindow()
            } else if mode == .desktop || (session == nil && reconnectWork == nil) {
                connect(mode: .apps)
            }
        }
    }

    // MARK: RDPSessionDelegate

    func sessionDidConnect(_ session: RDPSession) {
        guard session === self.session else { return }
        if mode == .desktop && signingOutForApps {
            // Show the taken-over session so the user can save their work and sign out
            // (Start > Sign out). The logoff is detected in didDisconnect, which reconnects in app mode.
            connectWindow.setBusy(true, status: L("Save your work on the remote screen, then choose Start → Sign out. remoteapps reconnects in app mode once you're signed out."))
            desktopWindow?.present()
        } else if mode == .desktop {
            connectWindow.setBusy(false, status: L("Connected"))
            connectWindow.window?.orderOut(nil)
            desktopWindow?.present()
        } else {
            connectWindow.setBusy(true, status: L("Connected, preparing remote apps…"))
        }
    }

    func sessionFoundOtherUserSignedIn(_ session: RDPSession) {
        guard session === self.session else { return }
        // In desktop mode the remote console shows the "take over this session?" prompt and the
        // connection proceeds once answered, so let it continue.
        guard mode == .apps else { return }
        // Apps-mode (RemoteApp) has no screen to show the "take over this session?" prompt, so the
        // server just refuses. Offer desktop mode, which does show that prompt and can take over.
        stopReconnecting()
        tearDownSession()
        connectWindow.offerDesktopMode(status: L("The remote PC is already in use (another user, or the same account signed in at the PC). App window mode can't connect. Desktop mode can take over that session; when it does, the remote PC is locked."))
        connectWindow.showWindow(nil)
        NSApp.activate()
    }

    func sessionDidBecomeReady(_ session: RDPSession) {
        guard session === self.session else { return }
        ready = true
        hasBeenReady = true
        refreshStatusItem()
        ClipboardBridge.shared.start()
        readyAt = Date()
        stopReconnecting()
        if let options = optionsOnSuccess, let credentials {
            if options.rememberPassword, CredentialStore.savePassword(credentials) {
                if options.autoConnect {
                    CredentialStore.setAutoConnect(true, host: credentials.host, user: credentials.username)
                }
            }
            if !options.autoConnect {
                CredentialStore.setAutoConnect(false, host: credentials.host, user: credentials.username)
            }
            optionsOnSuccess = nil
            updateToggleItems()
        }
        catalog.watchForExport()
        if mode == .apps {
            startMenu.userName = credentials?.username ?? ""
            startMenu.isDesktopMode = false
            if startMenu.window?.isVisible == true {
                startMenu.reload()
            } else {
                startMenu.present()
            }
            updateLoadingStatus()
        }
        if let app = pendingLaunch {
            pendingLaunch = nil
            session.launch(appID: app.appID)
        } else if mode == .apps, !restoredLastSession, let host = credentials?.host,
                  let ids = WorkspaceStore.lastSession(for: host) {
            // Reopen the programs left open last time. Only once: programs the user closes later stay closed.
            restoredLastSession = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.session != nil, self.ready else { return }
                let known = Set(self.catalog.apps.map(\.appID))
                for appID in ids where known.contains(appID) {
                    self.launch(self.remoteApp(forID: appID))
                }
            }
        }
    }

    func session(_ session: RDPSession, didDisconnect reason: RDPSession.DropReason, message: String?) {
        guard session === self.session else { return }
        tearDownSession()
        FileHandle.standardError.write(Data("[pstsc] disconnected: \(reason) \(message ?? "")\n".utf8))

        if signingOutForApps {
            signingOutForApps = false
            if reason == .loggedOff {
                // The old session is gone: a fresh app-mode session can start now.
                earlyLogoffs = 0
                connectWindow.setBusy(true, status: L("Connecting… %d%%", Int32(0)))
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.session == nil, self.credentials != nil else { return }
                    self.connect(mode: .apps)
                }
            } else {
                connectWindow.offerDesktopMode(status: L("Couldn't sign out the existing session. Sign out on the remote PC yourself, then connect again."))
                connectWindow.showWindow(nil)
                NSApp.activate()
            }
            return
        }

        // A logoff before this connection became ready, or within a minute of it, means the
        // RemoteApp session can't stay up. Three in a row = the remote PC isn't set up for
        // RemoteApp (enable-remoteapp.reg not applied, or applied without a restart); stop looping.
        let earlyLogoff = !ready || Date().timeIntervalSince(readyAt) < 60
        if reason == .loggedOff && mode == .apps && !userEndedRemoteSession {
            earlyLogoffs = earlyLogoff ? earlyLogoffs + 1 : 0
            if earlyLogoffs >= 3 {
                earlyLogoffs = 0
                stopReconnecting()
                pendingLaunch = nil
                // Most often the same account already has a desktop session (at the PC or from
                // another RDP client): Windows can't attach RemoteApp to it and logs off (code 12).
                connectWindow.offerDesktopMode(status: L("The remote PC refused the app-window connection. If the same account is signed in at the PC or from another remote desktop, sign out there and reconnect, or take it over in desktop mode. On a new PC, apply enable-remoteapp.reg and restart."))
                connectWindow.showWindow(nil)
                NSApp.activate()
                return
            }
        }

        switch reason {
        case .loggedOff where credentials != nil && !userEndedRemoteSession:
            // Windows ended the remote session (e.g. timed out): start a fresh one quietly.
            scheduleReconnect()
            return
        case .network where hasBeenReady && credentials != nil:
            // Keep the pending app: it runs once we are back.
            scheduleReconnect()
            return
        case .credentials:
            // A wrong saved password must not be tried again at every launch.
            if let credentials {
                CredentialStore.deletePassword(host: credentials.host, user: credentials.username)
            }
            credentials = nil
            updateToggleItems()
            connectWindow.showProblem(L("Check the password or account.") + (message.map { " (\($0))" } ?? ""),
                                      remedies: [.editPassword])
        default:
            // Say what kind of disconnect it was and what to do next, not just "disconnected".
            connectWindow.showProblem(DropExplanation.text(for: reason), remedies: credentials == nil ? [] : [.tryAgain])
        }
        stopReconnecting()
        pendingLaunch = nil
        userEndedRemoteSession = false
        connectWindow.showWindow(nil)
        NSApp.activate()
    }

    func session(_ session: RDPSession, clipboardText text: String) {
        guard session === self.session else { return }
        ClipboardBridge.shared.applyRemoteText(text)
    }

    func session(_ session: RDPSession, windowChanged info: RemoteWindowInfo) {
        guard session === self.session else { return }
        windowManager?.apply(info)
    }

    func session(_ session: RDPSession, windowRemoved id: UInt32) {
        guard session === self.session else { return }
        windowManager?.remove(id)
    }

    func session(_ session: RDPSession, framesChangedIn rect: CGRect, windowIds: Set<UInt32>) {
        guard session === self.session else { return }
        if mode == .desktop {
            desktopWindow?.refresh()
        } else {
            if let secure = secureDesktopWindow, secure.isVisible, !rect.isNull { secure.refresh() }
            windowManager?.refresh(rect, windowIds: windowIds)
        }
    }

    func session(_ session: RDPSession, failedToLaunch program: String, code: UInt16) {
        guard session === self.session else { return }
        let lower = program.lowercased()
        let isHelper = lower.contains("conhost.exe") || lower.contains("powershell.exe")

        // Code 1 (HOOK_NOT_LOADED): the session's RemoteApp shell isn't up yet, typically right
        // after logon. Send the same launch again shortly instead of reporting an error.
        if code == 1, launchRetries < 15 {
            launchRetries += 1
            let arguments = isHelper ? AppCatalog.helperArguments : (session.lastArguments[lower] ?? "")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak session] in
                guard let self, let session, session === self.session else { return }
                session.launch(program: program, arguments: arguments)
            }
            return
        }
        // Still code 1 after retrying: we landed in a regular desktop session (the same account is
        // signed in at the PC or from another remote desktop), where RemoteApp can't run.
        if code == 1 {
            tearDownSession()
            stopReconnecting()
            pendingLaunch = nil
            connectWindow.offerDesktopMode(status: L("The remote PC refused the app-window connection. If the same account is signed in at the PC or from another remote desktop, sign out there and reconnect, or take it over in desktop mode. On a new PC, apply enable-remoteapp.reg and restart."))
            connectWindow.showWindow(nil)
            NSApp.activate()
            return
        }

        // The helper failing means the remote PC isn't set up for RemoteApp; a user-launched
        // program failing is usually a bad path. Code 3 = not in the allow list.
        if isHelper {
            tearDownSession()
            connectWindow.showProblem(L("This remote PC isn't set up for remoteapps yet. Run enable-remoteapp.reg from the repository on the remote PC, restart it, then connect again."), remedies: [.tryAgain])
            connectWindow.showWindow(nil)
            NSApp.activate()
            return
        }

        let reason: String
        switch code {
        case 3: reason = L("RemoteApp isn't allowed on the remote PC. Apply enable-remoteapp.reg.")
        case 5: reason = L("The program wasn't found at that path on the remote PC.")
        default: reason = L("Check the RemoteApp setting on the remote PC and the program path.")
        }
        let alert = NSAlert()
        alert.messageText = L("Couldn't start the program")
        alert.informativeText = L("%@\nError code: %d\n%@", program, Int32(code), reason)
        alert.runModal()
    }

    func session(_ session: RDPSession, localMoveSizeStartedFor windowId: UInt32, type: UInt16) {
        guard session === self.session else { return }
        windowManager?.beginLocalMoveSize(windowId: windowId, type: type)
    }

    func session(_ session: RDPSession, windowId: UInt32, icon: CGImage) {
        guard session === self.session else { return }
        programs.iconArrived(windowId: windowId, icon: icon)
    }

    func session(_ session: RDPSession, windowId: UInt32, imageName: String, applicationId: String) {
        guard session === self.session else { return }
        programs.appIdArrived(windowId: windowId, imageName: imageName, applicationId: applicationId)
    }

    // MARK: Menus

    private func buildMenus() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L("Windows Start"), action: #selector(openWindowsStart), keyEquivalent: "")
        appMenu.addItem(withTitle: L("Start Menu (⌥Space, Anywhere)"), action: #selector(showLauncher), keyEquivalent: "")
        appMenu.addItem(withTitle: L("Next Remote Window (⌥`)"), action: #selector(cycleRemoteWindows), keyEquivalent: "")
        appMenu.addItem(withTitle: L("Settings…"), action: #selector(showSettings), keyEquivalent: ",")
        let modeItem = appMenu.addItem(withTitle: L("Show Windows Desktop"), action: #selector(toggleMode), keyEquivalent: "")
        modeMenuItem = modeItem
        appMenu.addItem(withTitle: L("Run Remote Program by Path…"), action: #selector(launchProgramByPath), keyEquivalent: "")
        appMenu.addItem(.separator())
        shareHomeItem = appMenu.addItem(withTitle: L("Share Mac Home Folder with Remote PC ('Mac' drive)"),
                                        action: #selector(toggleShareHome), keyEquivalent: "")
        shareClipboardItem = appMenu.addItem(withTitle: L("Share Mac Clipboard (Text)"),
                                             action: #selector(toggleShareClipboard), keyEquivalent: "")
        autoConnectItem = appMenu.addItem(withTitle: L("Connect Automatically at Launch (Saved in Keychain)"),
                                          action: #selector(toggleAutoConnect), keyEquivalent: "")
        loginItemItem = appMenu.addItem(withTitle: L("Open remoteapps at Login"), action: #selector(toggleLoginItem), keyEquivalent: "")
        appMenu.addItem(withTitle: L("Open Launchpad Apps Folder"), action: #selector(openLaunchersFolder), keyEquivalent: "")
        appMenu.addItem(withTitle: L("Remote PC Resource Usage…"), action: #selector(showRemoteResources), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("Report an Issue…"), action: #selector(reportIssue), keyEquivalent: "")
        appMenu.addItem(withTitle: L("Save Diagnostics…"), action: #selector(saveDiagnostics), keyEquivalent: "")
        updateItem = appMenu.addItem(withTitle: L("Check for Updates…"), action: #selector(checkForUpdates), keyEquivalent: "")
        updateToggleItems()
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L("Disconnect"), action: #selector(disconnect), keyEquivalent: "")
        appMenu.addItem(withTitle: L("Quit remoteapps"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        // Standard edit commands for the connect window's text fields. Remote windows take
        // Command shortcuts before the menu sees them (RemoteContentView.performKeyEquivalent).
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: L("Edit"))
        editMenu.addItem(withTitle: L("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        windowListMenu.delegate = self
        windowItem.submenu = windowListMenu
        main.addItem(windowItem)
        workspaceMenu.delegate = self
        let workspaceItem = NSMenuItem()
        workspaceItem.title = L("Workspace")
        workspaceItem.submenu = workspaceMenu
        appMenu.addItem(.separator())
        appMenu.addItem(workspaceItem)
        appProfileMenu.delegate = self
        let profileItem = NSMenuItem(title: L("Per-app optimization"), action: nil, keyEquivalent: "")
        profileItem.submenu = appProfileMenu
        appMenu.addItem(profileItem)

        NSApp.mainMenu = main
    }

    @objc private func showSettings() {
        settingsWindow.showWindow(nil)
    }

    private func updateToggleItems() {
        shareHomeItem?.state = UserDefaults.standard.bool(forKey: Pref.shareHome) ? .on : .off
        shareClipboardItem?.state = UserDefaults.standard.bool(forKey: Pref.shareClipboard) ? .on : .off
        autoConnectItem?.state = CredentialStore.autoConnectTarget != nil ? .on : .off
        loginItemItem?.state = LoginItem.isEnabled ? .on : .off
    }

    @objc private func toggleShareHome() {
        let defaults = UserDefaults.standard
        defaults.set(!defaults.bool(forKey: Pref.shareHome), forKey: Pref.shareHome)
        updateToggleItems()
        // Drives are announced at connect time: reconnect to apply.
        if session != nil {
            connect(mode: mode)
        }
    }

    @objc private func toggleAutoConnect() {
        // Turning it off keeps the saved password; only connecting at launch stops.
        if let target = CredentialStore.autoConnectTarget {
            CredentialStore.setAutoConnect(false, host: target.host, user: target.user)
        } else if let credentials, hasBeenReady, CredentialStore.savePassword(credentials) {
            CredentialStore.setAutoConnect(true, host: credentials.host, user: credentials.username)
        } else {
            showConnectWindow()
        }
        updateToggleItems()
    }

    @objc private func toggleLoginItem() {
        if let error = LoginItem.setEnabled(!LoginItem.isEnabled) {
            let alert = NSAlert()
            alert.messageText = L("Couldn't change the login item")
            alert.informativeText = L("This only works when remoteapps runs as remoteapps.app from the Applications folder.\n%@", error)
            alert.runModal()
        }
        updateToggleItems()
    }

    @objc private func showRemoteResources() {
        runResourceReport(showResult: true)
    }

    // MARK: Per-program profiles

    @objc private func setAppProfileMode(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: Any],
              let key = info["key"] as? String,
              let raw = info["mode"] as? Int,
              let mode = AppProfile.RefreshMode(rawValue: raw) else { return }
        AppProfile.setMode(mode, for: key)
    }

    @objc private func toggleAppProfilePinned(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        let pinned = !AppProfile.isPinned(key)
        AppProfile.setPinned(pinned, for: key)
        // Apply the new default to windows already on screen, not just the next ones.
        for window in Array(windowManager?.windows.values ?? [:].values) {
            if programs.program(forWindow: window.remoteId)?.key == key {
                window.setPinned(pinned)
            }
        }
    }

    @objc private func resetAppProfile(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        AppProfile.reset(key)
        for window in Array(windowManager?.windows.values ?? [:].values) {
            if programs.program(forWindow: window.remoteId)?.key == key {
                window.setPinned(false)
            }
        }
    }

    /// Drops a zip with the log and a state report on the Desktop; nothing leaves the Mac.
    @objc private func saveDiagnostics() {
        var extra: [String: String] = [
            "Host": credentials?.host ?? "(none)",
            "User": credentials?.username ?? "(none)",
            "Connected": ready ? "yes" : "no",
            "Mode": mode == .apps ? "apps" : "desktop",
            "Remote windows": String(windowManager?.windows.count ?? 0),
            "Reconnecting": reconnectWork == nil ? "no" : "yes",
        ]
        switch watchdog.state {
        case .reachable(let ms): extra["Remote PC"] = "reachable, \(ms) ms"
        case .checking: extra["Remote PC"] = "checking"
        case .unreachable: extra["Remote PC"] = "unreachable"
        case .idle: extra["Remote PC"] = "idle"
        }
        guard let zip = Diagnostics.saveBundle(extra: extra) else {
            showSimpleAlert(L("Could not save diagnostics."), "")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([zip])
        showSimpleAlert(L("Diagnostics saved."), zip.path)
    }

    /// Opens a pre-filled GitHub issue in the browser; nothing is sent until the user submits it.
    @objc private func reportIssue() {
        NSWorkspace.shared.open(Project.newIssueURL())
    }

    // MARK: Updates

    /// Asks GitHub for the newest release and, with one click, downloads and installs it.
    @objc private func checkForUpdates() {
        guard !updateInProgress else { return }
        updateItem?.title = L("Checking for Updates…")
        updateItem?.isEnabled = false
        Updater.shared.check { [weak self] result in
            guard let self else { return }
            self.updateItem?.title = L("Check for Updates…")
            self.updateItem?.isEnabled = true
            switch result {
            case .failure(let error):
                self.showSimpleAlert(L("Couldn't check for updates."), error.localizedDescription)
            case .success(nil):
                self.showSimpleAlert(L("You're up to date."), L("Current version %@", Updater.currentVersion))
            case .success(let release?):
                self.offerUpdate(release)
            }
        }
    }

    private func offerUpdate(_ release: Updater.Release) {
        let alert = NSAlert()
        alert.messageText = L("Version %@ is available", release.version)
        alert.informativeText = String(release.notes.prefix(1500))
        alert.addButton(withTitle: L("Download and Install"))
        alert.addButton(withTitle: L("Later"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        updateInProgress = true
        updateItem?.isEnabled = false
        Updater.shared.download(release, progress: { [weak self] fraction in
            self?.updateItem?.title = L("Downloading… %d%%", Int32(fraction * 100))
        }) { [weak self] result in
            guard let self else { return }
            self.updateInProgress = false
            self.updateItem?.title = L("Check for Updates…")
            self.updateItem?.isEnabled = true
            switch result {
            case .failure(let error):
                self.showSimpleAlert(L("Couldn't install the update."), error.localizedDescription)
            case .success(let dmg):
                let confirm = NSAlert()
                confirm.messageText = L("Restarting to install %@.", release.version)
                confirm.informativeText = L("The app will quit, be replaced, and reopen automatically.")
                confirm.addButton(withTitle: L("Restart Now"))
                confirm.addButton(withTitle: L("Later"))
                guard confirm.runModal() == .alertFirstButtonReturn else { return }
                do {
                    try Updater.installAndRelaunch(dmg: dmg)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { NSApp.terminate(nil) }
                } catch {
                    self.showSimpleAlert(L("Couldn't install the update."), error.localizedDescription)
                }
            }
        }
    }

    private func showSimpleAlert(_ message: String, _ details: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = details
        alert.addButton(withTitle: L("OK"))
        alert.runModal()
    }

    /// Runs the fixed resources.ps1 on the remote PC and logs (and optionally shows) its report.
    private func runResourceReport(showResult: Bool) {
        guard mode == .apps, ready, let session else {
            if showResult {
                let alert = NSAlert()
                alert.messageText = L("Measuring works only while connected in app window mode.")
                alert.runModal()
            }
            return
        }
        AppCatalog.prepareHelper()
        let started = Date()
        session.launch(program: AppCatalog.helperProgram, arguments: AppCatalog.resourceArguments)
        var waited = 0
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            waited += 1
            let file = AppCatalog.resourceReport
            if let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               modified >= started, let report = try? String(contentsOf: file, encoding: .utf8) {
                timer.invalidate()
                if showResult { self?.showReport(report) }
            } else if waited >= 30 {
                timer.invalidate()
                FileHandle.standardError.write(Data("[pstsc] remote resource report did not arrive\n".utf8))
            }
        }
    }

    private func showReport(_ report: String) {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        text.string = report
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        let scroll = NSScrollView(frame: text.frame)
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        let alert = NSAlert()
        alert.messageText = L("Remote PC Resource Usage")
        alert.informativeText = L("Measured the processes of the remoteapps session and the Remote Desktop service over 3 seconds.")
        alert.accessoryView = scroll
        NSApp.activate()
        alert.runModal()
    }

    @objc private func openLaunchersFolder() {
        NSWorkspace.shared.open(LauncherController.folder)
    }

    private func updateModeMenuTitle() {
        modeMenuItem?.title = mode == .apps ? L("Show Windows Desktop") : L("Back to App Window Mode")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === appProfileMenu {
            menu.removeAllItems()
            let running = programs.programs.values
                .filter { $0.windowIds.contains { windowManager?.isPresent($0) ?? false } }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if running.isEmpty {
                let empty = NSMenuItem(title: L("No remote apps are open right now"), action: nil, keyEquivalent: "")
                empty.isEnabled = false
                menu.addItem(empty)
                return
            }
            for program in running {
                let item = NSMenuItem(title: program.name, action: nil, keyEquivalent: "")
                let sub = NSMenu(title: program.name)
                let current = AppProfile.mode(for: program.key)
                for mode in AppProfile.RefreshMode.allCases {
                    let choice = NSMenuItem(title: mode.title, action: #selector(setAppProfileMode(_:)),
                                            keyEquivalent: "")
                    choice.target = self
                    choice.representedObject = ["key": program.key, "mode": mode.rawValue]
                    choice.state = mode == current ? .on : .off
                    sub.addItem(choice)
                }
                sub.addItem(.separator())
                let pin = NSMenuItem(title: L("Keep on top when opened"), action: #selector(toggleAppProfilePinned(_:)),
                                     keyEquivalent: "")
                pin.target = self
                pin.representedObject = program.key
                pin.state = AppProfile.isPinned(program.key) ? .on : .off
                sub.addItem(pin)
                let reset = NSMenuItem(title: L("Reset to defaults"), action: #selector(resetAppProfile(_:)),
                                       keyEquivalent: "")
                reset.target = self
                reset.representedObject = program.key
                sub.addItem(reset)
                item.submenu = sub
                menu.addItem(item)
            }
            return
        }
        if menu === workspaceMenu {
            menu.removeAllItems()
            let save = menu.addItem(withTitle: L("Save Workspace…"),
                                    action: #selector(saveWorkspace), keyEquivalent: "")
            save.target = self
            save.isEnabled = ready && !runningAppIDs().isEmpty
            let host = credentials?.host ?? ""
            let saved = WorkspaceStore.workspaces(for: host)
            menu.addItem(.separator())
            for workspace in saved {
                let item = NSMenuItem(title: workspace.name, action: #selector(openWorkspace(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = workspace
                item.isEnabled = ready
                menu.addItem(item)
            }
            if saved.isEmpty {
                let empty = NSMenuItem(title: L("No saved workspaces"), action: nil, keyEquivalent: "")
                empty.isEnabled = false
                menu.addItem(empty)
            }
            return
        }
        guard menu === windowListMenu else { return }
        menu.removeAllItems()
        let zoom = menu.addItem(withTitle: L("Fill the Screen"), action: #selector(toggleRemoteZoom), keyEquivalent: "f")
        zoom.keyEquivalentModifierMask = [.command, .option]
        zoom.target = self
        let pin = menu.addItem(withTitle: L("Keep on Top"), action: #selector(toggleRemotePinned), keyEquivalent: "t")
        pin.keyEquivalentModifierMask = [.command, .option]
        pin.target = self
        pin.state = activeRemoteWindow?.isPinned == true ? .on : .off
        let move = menu.addItem(withTitle: L("Move to Next Screen"), action: #selector(moveRemoteToNextDisplay), keyEquivalent: "")
        move.target = self
        move.isEnabled = NSScreen.screens.count > 1
        // Window titles often get pasted into bug reports; copying beats retyping.
        let copyTitle = menu.addItem(withTitle: L("Copy Window Title"), action: #selector(copyRemoteWindowTitle), keyEquivalent: "")
        copyTitle.target = self
        copyTitle.isEnabled = activeRemoteWindow != nil
        // With a dozen remote windows open, one command beats minimizing each.
        let minimizeAll = menu.addItem(withTitle: L("Minimize All"), action: #selector(minimizeAllRemoteWindows), keyEquivalent: "")
        minimizeAll.target = self
        minimizeAll.isEnabled = !(windowManager?.appWindows ?? []).filter(\.isVisible).isEmpty
        let restoreAll = menu.addItem(withTitle: L("Restore All"), action: #selector(restoreAllRemoteWindows), keyEquivalent: "")
        restoreAll.target = self
        restoreAll.isEnabled = !(windowManager?.appWindows ?? []).isEmpty
        menu.addItem(.separator())
        let windows = windowManager?.appWindows ?? []
        if windows.isEmpty {
            menu.addItem(withTitle: L("No Open Remote Windows"), action: nil, keyEquivalent: "")
        }
        for window in windows {
            let title = window.info.title.isEmpty ? L("(Untitled)") : window.info.title
            let item = NSMenuItem(title: title, action: #selector(showRemoteWindow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = window
            if window.info.showState == RemoteWindowInfo.showMinimized {
                item.title += L(" (Minimized)")
            }
            menu.addItem(item)
        }
    }

    /// The remote window the user is working with: the key window, else the last visible one.
    private var activeRemoteWindow: RemoteAppWindow? {
        if let window = NSApp.keyWindow as? RemoteAppWindow { return window }
        if let window = NSApp.mainWindow as? RemoteAppWindow { return window }
        return windowManager?.appWindows.first { $0.isVisible }
    }

    @objc private func toggleRemoteZoom() {
        guard let window = activeRemoteWindow else { return }
        window.toggleZoom()
    }

    @objc private func toggleRemotePinned() {
        guard let window = activeRemoteWindow else { return }
        window.togglePinned()
    }

    @objc private func moveRemoteToNextDisplay() {
        guard let window = activeRemoteWindow else { return }
        window.moveToNextDisplay()
    }

    @objc private func minimizeAllRemoteWindows() {
        guard let session, let manager = windowManager else { return }
        for window in manager.appWindows where window.isVisible && !window.info.isPopup {
            session.command(windowId: window.remoteId, RDPSession.commandMinimize)
        }
    }

    @objc private func restoreAllRemoteWindows() {
        guard let session, let manager = windowManager else { return }
        for window in manager.appWindows where !window.info.isPopup {
            session.command(windowId: window.remoteId, RDPSession.commandRestore)
        }
    }

    @objc private func copyRemoteWindowTitle() {
        guard let window = activeRemoteWindow else { return }
        let title = window.info.title.isEmpty ? L("(Untitled)") : window.info.title
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(title, forType: .string)
    }

    @objc private func showRemoteWindow(_ sender: NSMenuItem) {
        guard let window = sender.representedObject as? RemoteAppWindow else { return }
        windowManager?.bringToFront(window)
    }

    @objc private func showConnectWindow() {
        connectWindow.showWindow(nil)
        NSApp.activate()
    }

    /// Dock menu: change the address, account or password and connect to another PC.
    @objc private func connectToAnotherPC() {
        connectWindow.prepareForNewConnection(connected: session != nil)
        showConnectWindow()
    }

    @objc private func launchProgramByPath() {
        guard mode == .apps, ready, let session else {
            openWindowsStart()
            return
        }
        let alert = NSAlert()
        alert.messageText = L("Run Remote Program")
        alert.informativeText = L("Enter the full path of the program on the remote PC.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = #"C:\Program Files\...\program.exe"#
        alert.accessoryView = field
        alert.addButton(withTitle: L("Run"))
        alert.addButton(withTitle: L("Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let path = field.stringValue.trimmingCharacters(in: .whitespaces)
        if !path.isEmpty {
            session.launch(program: path)
        }
    }

    /// Displays were added, removed, rearranged or changed resolution. The session's screen layout
    /// was fixed when it connected, so windows would be mapped to the wrong places: reconnect with
    /// the new layout once things settle. Windows keeps the session, so programs stay open.
    private func displaysChanged() {
        displayChangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.ready, self.session != nil,
                  DisplayScale.currentLayout() != self.sessionDisplayLayout else { return }
            FileHandle.standardError.write(Data("[pstsc] display layout changed, reconnecting\n".utf8))
            self.reconnectNow()
        }
        displayChangeWork = work
        // Plugging in a display fires several notifications; only act once they stop.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    @objc private func reconnectNow() {
        guard let credentials else { return }
        FileHandle.standardError.write(Data("[pstsc] manual reconnect to \(credentials.host)\n".utf8))
        stopReconnecting()
        tearDownSession()
        connect(mode: mode, resuming: hasBeenReady)
    }

    @objc private func disconnect() {
        let wasReconnecting = reconnectWork != nil
        watchdog.stop()
        stopReconnecting()
        guard session != nil || wasReconnecting else { return }
        tearDownSession()
        pendingLaunch = nil
        connectWindow.setBusy(false, status: L("Disconnected."))
        connectWindow.showWindow(nil)
    }
}
