import AppKit

/// What to do with the password once a connection works.
struct ConnectOptions {
    /// Keep the password in the Keychain for next time.
    var rememberPassword: Bool
    /// Connect to this PC when remoteapps opens (needs a remembered password).
    var autoConnect: Bool
}

/// Saved PCs down the side, the selected PC's details on the right. Progress and problems show
/// under the form, with buttons for whatever fixes them.
final class ConnectWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    var onConnect: ((Credentials, ConnectOptions) -> Void)?
    /// Retry the last connection in desktop mode (takes over an in-use session).
    var onConnectDesktop: (() -> Void)?
    /// Sign out the account's existing session on the remote PC, then connect in app mode.
    var onSignOutAndConnect: (() -> Void)?

    /// A fix the status area can offer next to a problem.
    enum Remedy {
        case tryAgain, editPassword, desktopMode
    }

    // Sidebar
    private let table = NSTableView()
    private let addButton = NSButton()
    private let removeButton = NSButton()
    private let scanButton = NSButton(title: L("Find on Network"), target: nil, action: nil)
    private let scanner = NetworkScanner()
    private var discovered: [NetworkScanner.Host] = []
    private var scanning = false

    // Form
    private let nameField = NSTextField()
    private let hostField = NSTextField()
    private let userField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let rememberBox = NSButton(checkboxWithTitle: L("Remember password"), target: nil, action: nil)
    private let autoConnectBox = NSButton(checkboxWithTitle: L("Connect when remoteapps opens"), target: nil, action: nil)
    private let connectButton = NSButton(title: L("Connect"), target: nil, action: nil)

    // Status
    private let statusBox = NSStackView()
    private let statusIcon = NSImageView()
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let remedyRow = NSStackView()
    private let tryAgainButton = NSButton(title: L("Try Again"), target: nil, action: nil)
    private let editPasswordButton = NSButton(title: L("Edit Password"), target: nil, action: nil)
    private let desktopButton = NSButton(title: L("Use Desktop Mode"), target: nil, action: nil)
    private let signOutButton = NSButton(title: L("Sign Out Session and Connect"), target: nil, action: nil)

    private var pcs: [SavedPC] = []
    /// The PC in the form. Not in `pcs` until it is saved, when it is new or picked from the network.
    private var current = SavedPC()
    private var currentIsSaved: Bool { pcs.contains { $0.id == current.id } }
    /// Address and user as saved, so an edit can move the Keychain password along.
    private var savedHost = ""
    private var savedUser = ""
    private var busy = false

    private enum Row {
        case header(String)
        case pc(SavedPC)
        case found(NetworkScanner.Host)
    }
    private var rows: [Row] = []

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 440),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = L("Connect to a PC")
        window.titlebarAppearsTransparent = true
        window.contentMinSize = NSSize(width: 640, height: 400)
        window.setFrameAutosaveName("remoteapps.connect")
        super.init(window: window)

        let split = NSStackView(views: [makeSidebar(), makeDetails()])
        split.orientation = .horizontal
        split.spacing = 0
        split.alignment = .top
        split.distribution = .fill
        split.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(split)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            split.topAnchor.constraint(equalTo: content.topAnchor),
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content

        reload()
        selectInitialPC()
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Layout

    private func makeSidebar() -> NSView {
        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.widthAnchor.constraint(equalToConstant: 230).isActive = true

        let column = NSTableColumn(identifier: .init("pc"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .sourceList
        table.rowSizeStyle = .custom
        table.usesAutomaticRowHeights = true
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.focusRingType = .none
        table.menu = rowMenu()

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        for (button, symbol, label, action) in [
            (addButton, "plus", L("Add PC"), #selector(addPC)),
            (removeButton, "minus", L("Remove PC"), #selector(removePC)),
        ] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.bezelStyle = .smallSquare
            button.isBordered = false
            button.toolTip = label
            button.target = self
            button.action = action
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        }
        scanButton.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        scanButton.imagePosition = .imageLeading
        scanButton.controlSize = .small
        scanButton.bezelStyle = .push
        scanButton.target = self
        scanButton.action = #selector(scanNetwork)
        scanButton.toolTip = L("Look for Windows PCs on this network and on Tailscale")

        let bar = NSStackView(views: [addButton, removeButton, NSView(), scanButton])
        bar.orientation = .horizontal
        bar.spacing = 2
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 8, right: 10)
        bar.translatesAutoresizingMaskIntoConstraints = false

        sidebar.addSubview(scroll)
        sidebar.addSubview(bar)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: sidebar.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
        ])
        return sidebar
    }

    private func makeDetails() -> NSView {
        let heading = NSTextField(labelWithString: "")
        heading.font = .systemFont(ofSize: NSFont.systemFontSize + 4, weight: .semibold)
        headingLabel = heading

        nameField.placeholderString = L("Optional")
        hostField.placeholderString = L("192.168.0.10 or pc.example.com")
        userField.placeholderString = L("User name or MicrosoftAccount\\email")
        for field in [nameField, hostField, userField, passwordField] {
            field.delegate = self
            field.translatesAutoresizingMaskIntoConstraints = false
        }

        rememberBox.target = self
        rememberBox.action = #selector(rememberChanged)
        autoConnectBox.target = self
        autoConnectBox.action = #selector(autoConnectChanged)

        let grid = NSGridView(views: [
            [label(L("Name")), nameField],
            [label(L("Address")), hostField],
            [label(L("User")), userField],
            [label(L("Password")), passwordField],
            [NSGridCell.emptyContentView, rememberBox],
            [NSGridCell.emptyContentView, autoConnectBox],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.row(at: 4).topPadding = 4
        grid.translatesAutoresizingMaskIntoConstraints = false
        hostField.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true

        // Status: an icon or spinner, the message, and the buttons that fix the problem.
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        statusIcon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.isSelectable = true
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let messageRow = NSStackView(views: [spinner, statusIcon, statusLabel])
        messageRow.orientation = .horizontal
        messageRow.alignment = .top
        messageRow.spacing = 8

        for (button, action) in [(tryAgainButton, #selector(connect)),
                                 (editPasswordButton, #selector(editPassword)),
                                 (desktopButton, #selector(connectDesktop)),
                                 (signOutButton, #selector(signOutAndConnect))] {
            button.bezelStyle = .push
            button.controlSize = .small
            button.target = self
            button.action = action
        }
        remedyRow.setViews([tryAgainButton, editPasswordButton, desktopButton, signOutButton], in: .leading)
        remedyRow.orientation = .horizontal
        remedyRow.spacing = 8
        remedyRow.edgeInsets = NSEdgeInsets(top: 0, left: 26, bottom: 0, right: 0)

        statusBox.setViews([messageRow, remedyRow], in: .top)
        statusBox.orientation = .vertical
        statusBox.alignment = .leading
        statusBox.spacing = 8
        statusBox.isHidden = true

        connectButton.keyEquivalent = "\r"
        connectButton.bezelStyle = .push
        connectButton.controlSize = .large
        connectButton.target = self
        connectButton.action = #selector(connect)
        let buttons = NSStackView(views: [NSView(), connectButton])
        buttons.orientation = .horizontal

        let stack = NSStackView(views: [heading, grid, statusBox, NSView(), buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.setCustomSpacing(14, after: heading)
        stack.edgeInsets = NSEdgeInsets(top: 44, left: 28, bottom: 20, right: 28)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        for view in [statusBox, buttons] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -56).isActive = true
        }
        statusLabel.widthAnchor.constraint(lessThanOrEqualTo: statusBox.widthAnchor, constant: -26).isActive = true
        return stack
    }

    private var headingLabel: NSTextField?

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.textColor = .secondaryLabelColor
        return field
    }

    private func rowMenu() -> NSMenu {
        let menu = NSMenu()
        let remove = NSMenuItem(title: L("Remove PC"), action: #selector(removeClickedPC), keyEquivalent: "")
        remove.target = self
        menu.addItem(remove)
        return menu
    }

    // MARK: Public API (used by AppDelegate)

    /// Opens the form for connecting to another PC (or with another account). The current
    /// connection stays until Connect.
    func prepareForNewConnection(connected: Bool) {
        reload()
        selectInitialPC()
        setBusy(false, status: connected ? L("Clicking Connect ends the current connection and connects to the new PC.") : "")
    }

    /// Progress (busy) or a plain message. Empty text hides the status area.
    func setBusy(_ busy: Bool, status: String) {
        self.busy = busy
        connectButton.isEnabled = !busy
        showStatus(status, symbol: nil, spinning: busy, remedies: [])
    }

    /// A problem with the buttons that fix it.
    func showProblem(_ text: String, remedies: [Remedy]) {
        busy = false
        connectButton.isEnabled = true
        showStatus(text, symbol: "exclamationmark.triangle.fill", spinning: false, remedies: remedies)
        if remedies.contains(.editPassword) { editPassword() }
    }

    /// The PC is in use by another session: offer desktop mode or signing that session out.
    func offerDesktopMode(status: String) {
        showProblem(status, remedies: [.desktopMode])
    }

    private func showStatus(_ text: String, symbol: String?, spinning: Bool, remedies: [Remedy]) {
        statusBox.isHidden = text.isEmpty
        statusLabel.stringValue = text
        spinner.isHidden = !spinning
        if spinning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        statusIcon.isHidden = symbol == nil || spinning
        if let symbol {
            statusIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            statusIcon.contentTintColor = .systemOrange
        }
        tryAgainButton.isHidden = !remedies.contains(.tryAgain)
        editPasswordButton.isHidden = !remedies.contains(.editPassword)
        desktopButton.isHidden = !remedies.contains(.desktopMode)
        signOutButton.isHidden = !remedies.contains(.desktopMode)
        remedyRow.isHidden = remedies.isEmpty
    }

    // MARK: List

    private func reload() {
        pcs = SavedPCStore.all
        rows = pcs.map { .pc($0) }
        // A PC being filled in shows at the end of the list until it is saved.
        if !currentIsSaved, !isDiscovered(current) {
            rows.append(.pc(current))
        }
        let fresh = discovered.filter { host in !pcs.contains { $0.host.caseInsensitiveCompare(host.address) == .orderedSame } }
        if scanning || !fresh.isEmpty {
            rows.append(.header(scanning ? L("Searching…") : L("On This Network")))
            rows += fresh.map { .found($0) }
        }
        if !scanning, fresh.isEmpty, didScan {
            rows.append(.header(L("No other PCs found")))
        }
        table.reloadData()
        selectRowForCurrent()
        removeButton.isEnabled = currentIsSaved
    }

    private var didScan = false

    private func isDiscovered(_ pc: SavedPC) -> Bool {
        !pc.host.isEmpty && pc.name.isEmpty && pc.user.isEmpty
            && discovered.contains { $0.address.caseInsensitiveCompare(pc.host) == .orderedSame }
    }

    private func selectRowForCurrent() {
        let index = rows.firstIndex { row in
            switch row {
            case .pc(let pc): return pc.id == current.id
            case .found(let host): return isDiscovered(current) && host.address == current.host
            case .header: return false
            }
        }
        if let index {
            table.selectRowIndexes([index], byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
    }

    private func selectInitialPC() {
        let pcs = SavedPCStore.all
        if let last = CredentialStore.lastUsed,
           let pc = pcs.first(where: { $0.matches(host: last.host, user: last.user) }) ?? pcs.first(where: {
               $0.host.caseInsensitiveCompare(last.host) == .orderedSame }) {
            show(pc)
        } else if let first = pcs.first {
            show(first)
        } else {
            show(SavedPC())
        }
    }

    /// Puts a PC in the form. Leaving a new PC that was never filled in drops it.
    private func show(_ pc: SavedPC) {
        // Clicking away from a new PC that has an address keeps it; an empty one just goes.
        if pc.id != current.id, !currentIsSaved, !current.host.isEmpty, !isDiscovered(current) {
            SavedPCStore.upsert(current)
        }
        current = pc
        savedHost = pc.host
        savedUser = pc.user
        nameField.stringValue = pc.name
        nameField.placeholderString = pc.host.isEmpty ? L("Optional") : pc.host
        hostField.stringValue = pc.host
        userField.stringValue = pc.user
        passwordField.stringValue = ""
        rememberBox.state = pc.rememberPassword ? .on : .off
        refreshPasswordState()
        if !busy { showStatus("", symbol: nil, spinning: false, remedies: []) }
        reload()
        let first: NSView = pc.host.isEmpty ? hostField : (pc.user.isEmpty ? userField
            : (CredentialStore.hasPassword(host: pc.host, user: pc.user) ? connectButton : passwordField))
        window?.makeFirstResponder(first)
        window?.initialFirstResponder = first
    }

    /// The password placeholder says whether one is saved; auto-connect needs a remembered password.
    private func refreshPasswordState() {
        let saved = CredentialStore.hasPassword(host: current.host, user: current.user)
        passwordField.placeholderString = saved ? L("Saved in Keychain") : L("Required")
        autoConnectBox.isEnabled = rememberBox.state == .on
        autoConnectBox.state = rememberBox.state == .on
            && CredentialStore.isAutoConnect(host: current.host, user: current.user) ? .on : .off
        headingLabel?.stringValue = currentIsSaved || !current.host.isEmpty ? current.title : L("New PC")
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .header = rows[row] { return false }
        return true
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let text):
            let field = NSTextField(labelWithString: text)
            field.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
            field.textColor = .secondaryLabelColor
            return field
        case .pc(let pc):
            let auto = CredentialStore.isAutoConnect(host: pc.host, user: pc.user)
            return PCCell(title: pc.title, subtitle: pc.subtitle,
                          symbol: "desktopcomputer", opensAtLaunch: auto)
        case .found(let host):
            let detail = host.label.map { "\(host.address) · \($0)" } ?? host.address
            return PCCell(title: host.label ?? host.address, subtitle: "\(detail) · \(host.latencyMS) ms",
                          symbol: "network", opensAtLaunch: false)
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        guard row >= 0, row < rows.count else { return }
        switch rows[row] {
        case .pc(let pc) where pc.id != current.id:
            show(pc)
        case .found(let host) where !(isDiscovered(current) && current.host == host.address):
            show(SavedPC(host: host.address))
        default:
            break
        }
    }

    // MARK: Editing

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field !== passwordField else { return }
        current.name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        current.host = hostField.stringValue.trimmingCharacters(in: .whitespaces)
        current.user = userField.stringValue.trimmingCharacters(in: .whitespaces)
        nameField.placeholderString = current.host.isEmpty ? L("Optional") : current.host
        headingLabel?.stringValue = current.host.isEmpty && current.name.isEmpty ? L("New PC") : current.title
        if currentIsSaved {
            SavedPCStore.upsert(current)
            pcs = SavedPCStore.all
            if let index = rows.firstIndex(where: { if case .pc(let pc) = $0 { return pc.id == current.id }; return false }) {
                rows[index] = .pc(current)
                table.reloadData(forRowIndexes: [index], columnIndexes: [0])
            }
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === hostField || field === userField else { return }
        // The Keychain item is named after user@address: carry the saved password to the new name.
        if currentIsSaved, current.host != savedHost || current.user != savedUser {
            CredentialStore.movePassword(fromHost: savedHost, fromUser: savedUser, toHost: current.host, toUser: current.user)
            savedHost = current.host
            savedUser = current.user
        }
        refreshPasswordState()
    }

    @objc private func rememberChanged() {
        current.rememberPassword = rememberBox.state == .on
        if currentIsSaved { SavedPCStore.upsert(current) }
        if !current.rememberPassword {
            // Unticking means "don't keep it": forget it now, not only after the next connection.
            CredentialStore.deletePassword(host: current.host, user: current.user)
            CredentialStore.setAutoConnect(false, host: current.host, user: current.user)
        }
        refreshPasswordState()
        reload()
    }

    @objc private func autoConnectChanged() {
        // With a saved password this applies now; otherwise once the next connection works.
        if autoConnectBox.state == .off || CredentialStore.hasPassword(host: current.host, user: current.user) {
            CredentialStore.setAutoConnect(autoConnectBox.state == .on, host: current.host, user: current.user)
            reload()
        }
    }

    @objc private func addPC() {
        show(SavedPC())
    }

    @objc private func removePC() {
        guard currentIsSaved else { return }
        confirmRemove(current)
    }

    @objc private func removeClickedPC() {
        let row = table.clickedRow
        guard row >= 0, row < rows.count, case .pc(let pc) = rows[row], pcs.contains(where: { $0.id == pc.id }) else { return }
        confirmRemove(pc)
    }

    private func confirmRemove(_ pc: SavedPC) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = L("Remove “%@”?", pc.title)
        alert.informativeText = L("Its saved password is deleted from the Keychain too.")
        alert.addButton(withTitle: L("Remove"))
        alert.addButton(withTitle: L("Cancel"))
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            CredentialStore.deletePassword(host: pc.host, user: pc.user)
            CredentialStore.setAutoConnect(false, host: pc.host, user: pc.user)
            SavedPCStore.remove(id: pc.id)
            let rest = SavedPCStore.all
            self.show(rest.first ?? SavedPC())
        }
    }

    @objc private func editPassword() {
        passwordField.stringValue = ""
        passwordField.placeholderString = L("Required")
        window?.makeFirstResponder(passwordField)
    }

    // MARK: Connecting

    @objc private func connect() {
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: hostField))
        guard !current.host.isEmpty else {
            showProblem(L("Enter the PC's address."), remedies: [])
            window?.makeFirstResponder(hostField)
            return
        }
        guard !current.user.isEmpty else {
            showProblem(L("Enter the user name."), remedies: [])
            window?.makeFirstResponder(userField)
            return
        }
        var password = passwordField.stringValue
        if password.isEmpty, let saved = CredentialStore.password(host: current.host, user: current.user) {
            password = saved
        }
        guard !password.isEmpty else {
            showProblem(L("Enter the password."), remedies: [])
            window?.makeFirstResponder(passwordField)
            return
        }

        // Connecting saves the PC to the list; a typed password is only kept once it works.
        if !currentIsSaved { SavedPCStore.upsert(current) }
        if current.host != savedHost || current.user != savedUser {
            CredentialStore.movePassword(fromHost: savedHost, fromUser: savedUser, toHost: current.host, toUser: current.user)
        }
        savedHost = current.host
        savedUser = current.user
        CredentialStore.setLastUsed(host: current.host, user: current.user)
        passwordField.stringValue = ""
        reload()
        refreshPasswordState()

        let options = ConnectOptions(rememberPassword: rememberBox.state == .on,
                                     autoConnect: rememberBox.state == .on && autoConnectBox.state == .on)
        setBusy(true, status: L("Connecting… %d%%", Int32(0)))
        onConnect?(Credentials(host: current.host, username: current.user, password: password), options)
    }

    @objc private func scanNetwork() {
        scanning = true
        scanButton.isEnabled = false
        reload()
        scanner.scan { [weak self] hosts in
            guard let self else { return }
            self.discovered = hosts
            self.scanning = false
            self.didScan = true
            self.scanButton.isEnabled = true
            self.reload()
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

/// One sidebar row: an icon, the PC's name, and "user @ address" underneath.
private final class PCCell: NSTableCellView {
    init(title: String, subtitle: String, symbol: String, opensAtLaunch: Bool) {
        super.init(frame: .zero)
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 16, weight: .regular)
        icon.contentTintColor = .controlAccentColor
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let titleField = NSTextField(labelWithString: title)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var lines: [NSView] = [titleField]
        let detail = subtitle
        if !detail.isEmpty {
            let detailField = NSTextField(labelWithString: detail)
            detailField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            detailField.lineBreakMode = .byTruncatingTail
            detailField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            detailField.textColor = .secondaryLabelColor
            lines.append(detailField)
        }
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        text.setClippingResistancePriority(.defaultLow, for: .horizontal)
        var views: [NSView] = [icon, text]
        // A small power symbol marks the PC that remoteapps connects to when it opens.
        if opensAtLaunch {
            let mark = NSImageView(image: NSImage(systemSymbolName: "power", accessibilityDescription: L("Opens at launch")) ?? NSImage())
            mark.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
            mark.contentTintColor = .secondaryLabelColor
            mark.toolTip = L("Opens at launch")
            mark.setContentHuggingPriority(.required, for: .horizontal)
            mark.setContentCompressionResistancePriority(.required, for: .horizontal)
            views += [NSView(), mark]
        }
        let row = NSStackView(views: views)
        row.setClippingResistancePriority(.defaultLow, for: .horizontal)
        row.orientation = .horizontal
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 5, left: 2, bottom: 5, right: 4)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        textField = titleField
        setAccessibilityLabel([title, detail, opensAtLaunch ? L("Opens at launch") : ""]
            .filter { !$0.isEmpty }.joined(separator: ", "))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
