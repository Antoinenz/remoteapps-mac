import AppKit

struct Credentials {
    var host: String
    var username: String
    var password: String
}

/// Asks for the remote PC and account. Everything except the password is remembered.
final class ConnectWindowController: NSWindowController {
    /// remember: save the password in the Keychain and connect automatically from now on.
    var onConnect: ((Credentials, _ remember: Bool) -> Void)?
    /// Retry the last connection in desktop mode (takes over an in-use session).
    var onConnectDesktop: (() -> Void)?
    /// Sign out the account's existing session on the remote PC, then connect in app mode.
    var onSignOutAndConnect: (() -> Void)?

    private let hostField = NSTextField()
    private let userField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let statusLabel = NSTextField(labelWithString: "")
    private let desktopButton = NSButton(title: L("Connect in Desktop Mode"), target: nil, action: nil)
    private let signOutButton = NSButton(title: L("Sign Out Session and Connect"), target: nil, action: nil)
    private let connectButton = NSButton(title: L("Connect"), target: nil, action: nil)
    private let rememberBox = NSButton(checkboxWithTitle: L("Save the password in the Keychain and connect automatically next time"), target: nil, action: nil)
    private let profilePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private let scanButton = NSButton(title: L("Find on Network"), target: nil, action: nil)
    private let scanStatus = NSTextField(labelWithString: "")
    private let scanner = NetworkScanner()
    private var discovered: [NetworkScanner.Host] = []

    private enum Key {
        static let host = "host"
        static let user = "username"
        static let recent = "recentPCs"
    }

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 320),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = L("remoteapps — Connect to Remote PC")
        super.init(window: window)

        let defaults = UserDefaults.standard
        hostField.stringValue = defaults.string(forKey: Key.host) ?? ""
        userField.stringValue = defaults.string(forKey: Key.user) ?? ""
        hostField.placeholderString = L("192.168.0.10 or pc.example.com")
        userField.placeholderString = L("User name or MicrosoftAccount\\email")

        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 5

        connectButton.target = self
        connectButton.action = #selector(connect)
        connectButton.keyEquivalent = "\r"
        connectButton.bezelStyle = .push

        desktopButton.target = self
        desktopButton.action = #selector(connectDesktop)
        desktopButton.bezelStyle = .push
        desktopButton.isHidden = true

        signOutButton.target = self
        signOutButton.action = #selector(signOutAndConnect)
        signOutButton.bezelStyle = .push
        signOutButton.isHidden = true

        profilePopUp.target = self
        profilePopUp.action = #selector(profileChosen)
        profilePopUp.setContentHuggingPriority(.defaultLow, for: .horizontal)
        scanButton.bezelStyle = .rounded
        scanButton.target = self
        scanButton.action = #selector(scanNetwork)
        scanStatus.textColor = .secondaryLabelColor
        scanStatus.font = .systemFont(ofSize: 11)
        let scanRow = NSStackView(views: [scanButton, scanStatus])
        scanRow.orientation = .horizontal
        scanRow.spacing = 10

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: L("Saved PCs")), profilePopUp],
            [NSTextField(labelWithString: L("Remote PC address")), hostField],
            [NSTextField(labelWithString: L("User")), userField],
            [NSTextField(labelWithString: L("Password")), passwordField],
            [NSGridCell.emptyContentView, rememberBox],
            [NSGridCell.emptyContentView, scanRow],
        ])
        rememberBox.state = .on
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.column(at: 1).width = 300

        let buttons = NSStackView(views: [statusLabel, signOutButton, desktopButton, connectButton])
        buttons.orientation = .horizontal
        buttons.distribution = .fill
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [grid, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content
        reloadProfiles()
        window.center()
        window.initialFirstResponder = hostField.stringValue.isEmpty ? hostField : passwordField
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Opens the form for connecting to another PC (or with another account): the last address and
    /// user are filled in, the password is asked again. The current connection stays until Connect.
    func prepareForNewConnection(connected: Bool) {
        let defaults = UserDefaults.standard
        hostField.stringValue = defaults.string(forKey: Key.host) ?? ""
        userField.stringValue = defaults.string(forKey: Key.user) ?? ""
        passwordField.stringValue = ""
        setBusy(false, status: connected ? L("Clicking Connect ends the current connection and connects to the new PC.") : "")
        reloadProfiles()
        window?.makeFirstResponder(hostField)
    }

    func setBusy(_ busy: Bool, status: String) {
        connectButton.isEnabled = !busy
        statusLabel.stringValue = status
        desktopButton.isHidden = true
        signOutButton.isHidden = true
    }

    /// Shows a status plus a "connect in desktop mode" button (e.g. a session is already in use).
    func offerDesktopMode(status: String) {
        connectButton.isEnabled = true
        statusLabel.stringValue = status
        desktopButton.isHidden = false
        signOutButton.isHidden = false
    }

    @objc private func connect() {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespaces)
        let user = userField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !user.isEmpty, !passwordField.stringValue.isEmpty else {
            setBusy(false, status: L("Enter the address, user and password."))
            return
        }

        let defaults = UserDefaults.standard
        defaults.set(host, forKey: Key.host)
        defaults.set(user, forKey: Key.user)
        rememberRecent(host: host, user: user)

        let credentials = Credentials(host: host, username: user, password: passwordField.stringValue)
        passwordField.stringValue = ""
        setBusy(true, status: L("Connecting… %d%%", Int32(0)))
        onConnect?(credentials, rememberBox.state == .on)
    }

    // MARK: Saved PCs and discovery

    private func rememberRecent(host: String, user: String) {
        let defaults = UserDefaults.standard
        var list = (defaults.array(forKey: Key.recent) as? [[String: String]]) ?? []
        list.removeAll { $0["host"]?.lowercased() == host.lowercased() }
        list.insert(["host": host, "user": user], at: 0)
        defaults.set(Array(list.prefix(8)), forKey: Key.recent)
        reloadProfiles()
    }

    private func reloadProfiles() {
        profilePopUp.removeAllItems()
        let recents = (UserDefaults.standard.array(forKey: Key.recent) as? [[String: String]]) ?? []
        if recents.isEmpty && discovered.isEmpty {
            profilePopUp.addItem(withTitle: L("No saved PCs"))
            profilePopUp.isEnabled = false
            return
        }
        profilePopUp.isEnabled = true
        for entry in recents {
            guard let host = entry["host"] else { continue }
            let user = entry["user"] ?? ""
            let title = user.isEmpty ? host : "\(user) @ \(host)"
            profilePopUp.addItem(withTitle: title)
            profilePopUp.lastItem?.representedObject = [host, user]
        }
        // Switching PCs keeps the old entry; each gets a remove item so the list doesn't only grow.
        if !recents.isEmpty {
            profilePopUp.menu?.addItem(.separator())
            for entry in recents {
                guard let host = entry["host"] else { continue }
                let title = L("Remove %@ from the list", host)
                let item = NSMenuItem(title: title, action: #selector(removeRecent(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = host
                profilePopUp.menu?.addItem(item)
            }
        }
        if !discovered.isEmpty {
            if !recents.isEmpty { profilePopUp.menu?.addItem(.separator()) }
            let header = NSMenuItem(title: L("On This Network"), action: nil, keyEquivalent: "")
            header.isEnabled = false
            profilePopUp.menu?.addItem(header)
            for host in discovered {
                let name = host.label.map { "\($0) — " } ?? ""
                profilePopUp.addItem(withTitle: "\(name)\(host.address) · \(host.latencyMS) ms")
                profilePopUp.lastItem?.representedObject = [host.address, ""]
            }
        }
        // Do not land on the disabled "On This Network" header when there are no recent PCs.
        profilePopUp.selectItem(at: recents.isEmpty ? 1 : 0)
    }

    @objc private func removeRecent(_ sender: NSMenuItem) {
        guard let host = sender.representedObject as? String else { return }
        let defaults = UserDefaults.standard
        var list = (defaults.array(forKey: Key.recent) as? [[String: String]]) ?? []
        list.removeAll { $0["host"]?.caseInsensitiveCompare(host) == .orderedSame }
        defaults.set(list, forKey: Key.recent)
        reloadProfiles()
    }

    @objc private func profileChosen() {
        guard let pair = profilePopUp.selectedItem?.representedObject as? [String], pair.count == 2 else { return }
        hostField.stringValue = pair[0]
        if !pair[1].isEmpty { userField.stringValue = pair[1] }
        window?.makeFirstResponder(passwordField)
    }

    @objc private func scanNetwork() {
        scanButton.isEnabled = false
        scanStatus.stringValue = L("Searching…")
        scanner.scan { [weak self] hosts in
            guard let self else { return }
            self.discovered = hosts
            self.scanButton.isEnabled = true
            self.scanStatus.stringValue = hosts.isEmpty
                ? L("No PC with port 3389 responded.")
                : L("Found %d", hosts.count)
            self.reloadProfiles()
        }
    }

    @objc private func signOutAndConnect() {
        guard let window else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("Sign out the existing session on the remote PC?")
        alert.informativeText = L("remoteapps shows the existing session on the remote PC. Save your work and choose Start → Sign out; remoteapps then reconnects in app mode. Signing out closes every program in that session.")
        alert.addButton(withTitle: L("Continue"))
        alert.addButton(withTitle: L("Cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.setBusy(true, status: L("Connecting in desktop mode…"))
            self.onSignOutAndConnect?()
        }
    }

    @objc private func connectDesktop() {
        setBusy(true, status: L("Connecting in desktop mode…"))
        onConnectDesktop?()
    }
}
