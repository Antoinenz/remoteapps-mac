import AppKit
import Network

/// The first thing a new user sees. Without it there is only a window asking for an IP and password,
/// with no hint that RemoteApp must be turned on in Windows first: where most people give up.
///
/// Three steps: turn on RemoteApp in Windows (with the .reg file and the setup guide), enter the
/// connection details, and where to look if it won't connect. One page, no new dependencies.
final class FirstRunWindowController: NSWindowController {
    /// Called when the user starts connecting; hands over to the main window.
    var onStart: (() -> Void)?
    /// Called when the user chose Later: the guide closes and the connect window shows as usual.
    var onSkip: (() -> Void)?

    private let steps = NSStackView()

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 560),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = L("Welcome to remoteapps")
        window.center()
        super.init(window: window)
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func build() {
        guard let window, let content = window.contentView else { return }

        let title = NSTextField(labelWithString: L("Welcome to remoteapps"))
        title.font = .systemFont(ofSize: 24, weight: .semibold)

        let subtitle = NSTextField(labelWithString: L("Turn programs on another Windows PC into separate Mac windows. Three steps."))
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byWordWrapping
        subtitle.maximumNumberOfLines = 3

        steps.orientation = .vertical
        steps.alignment = .leading
        steps.spacing = 18

        steps.addArrangedSubview(step(
            number: "1",
            title: L("Turn on RemoteApp on that Windows PC"),
            detail: L("Needs Windows 10/11 Pro, Enterprise or Server - Home won't work. Run enable-remoteapp.reg, then restart once."),
            actions: [
                (L("Download enable-remoteapp.reg"), #selector(openRemoteAppReg)),
                (L("Open the illustrated guide"), #selector(openGuide)),
            ]))

        steps.addArrangedSubview(step(
            number: "2",
            title: L("Come back and enter that PC's address and account"),
            detail: L("The address is that Windows PC's LAN IP (e.g. 192.168.1.20). Both machines must share a network, or be joined by VPN."),
            actions: [(L("Find on Network"), #selector(scanHint))]))

        steps.addArrangedSubview(step(
            number: "3",
            title: L("Once connected, remote programs appear in Launchpad"),
            detail: L("Each remote program gets a launcher in ~/Applications/remoteapps, and ⌥Space opens the remote Start menu."),
            actions: [(L("Can't connect? Test it first"), #selector(diagnose))]))

        let skip = NSButton(title: L("Later"), target: self, action: #selector(skip))
        skip.bezelStyle = .rounded
        let start = NSButton(title: L("Start Connecting"), target: self, action: #selector(start))
        start.bezelStyle = .rounded
        start.keyEquivalent = "\r"

        let buttons = NSStackView(views: [skip, start])
        buttons.orientation = .horizontal
        buttons.spacing = 10

        let stack = NSStackView(views: [title, subtitle, steps, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -32),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 28),
            buttons.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
        ])
    }

    private func step(number: String, title: String, detail: String,
                      actions: [(String, Selector)]) -> NSView {
        let badge = NSTextField(labelWithString: number)
        badge.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        badge.textColor = .white
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        badge.layer?.cornerRadius = 11
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.widthAnchor.constraint(equalToConstant: 22).isActive = true
        badge.heightAnchor.constraint(equalToConstant: 22).isActive = true

        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 14, weight: .medium)
        heading.lineBreakMode = .byWordWrapping
        heading.maximumNumberOfLines = 2

        let body = NSTextField(labelWithString: detail)
        body.font = .systemFont(ofSize: 12)
        body.textColor = .secondaryLabelColor
        body.lineBreakMode = .byWordWrapping
        body.maximumNumberOfLines = 4

        var views: [NSView] = [heading, body]
        if !actions.isEmpty {
            let row = NSStackView(views: actions.map { title, action in
                let button = NSButton(title: title, target: self, action: action)
                button.bezelStyle = .inline
                button.isBordered = false
                button.contentTintColor = .linkColor
                return button
            })
            row.orientation = .horizontal
            row.spacing = 16
            views.append(row)
        }

        let text = NSStackView(views: views)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4

        let row = NSStackView(views: [badge, text])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 12
        return row
    }

    // MARK: Actions

    @objc private func start() {
        window?.orderOut(nil)
        onStart?()
    }

    @objc private func skip() {
        UserDefaults.standard.set(true, forKey: FirstRun.completedKey)
        window?.orderOut(nil)
        onSkip?()
    }

    @objc private func openRemoteAppReg() {
        // remote/enable-remoteapp.reg is bundled in the app; fall back to the repository page without it.
        if let url = Bundle.main.url(forResource: "enable-remoteapp", withExtension: "reg") {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(Project.remoteAppRegURL)
        }
    }

    @objc private func openGuide() {
        NSWorkspace.shared.open(Project.setupGuideURL)
    }

    /// The usual reasons a connection fails: wrong address, port 3389 closed, RemoteApp not turned on.
    /// Testing an address here is quicker than reading a troubleshooting page.
    @objc private func diagnose() {
        let alert = NSAlert()
        alert.messageText = L("Test the connection")
        alert.informativeText = L("Enter that Windows PC's address and press Test. This only checks whether port 3389 is open; it does not sign in.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "192.168.1.20"
        alert.accessoryView = field
        alert.addButton(withTitle: L("Test"))
        alert.addButton(withTitle: L("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let host = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }

        let result = NSAlert()
        result.messageText = L("Testing %@…", host)
        result.addButton(withTitle: L("OK"))
        // Show an in-progress dialog and update its text when the probe answers.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.probe(host: host) { ok, detail in
                result.messageText = ok ? L("Can reach %@", host) : L("Cannot reach %@", host)
                result.informativeText = detail
            }
            result.runModal()
        }
    }

    /// One TCP handshake: answers "reachable, and how fast", without signing in.
    private func probe(host: String, completion: @escaping (Bool, String) -> Void) {
        let start = Date()
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: NWEndpoint.Port(rawValue: 3389) ?? 3389,
                                      using: .tcp)
        var done = false
        let finish: (Bool) -> Void = { ok in
            DispatchQueue.main.async {
                guard !done else { return }
                done = true
                connection.cancel()
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                completion(ok, ok
                    ? L("Port 3389 is open, %d ms. Go back and enter the address and account.", Int32(ms))
                    : L("Port 3389 is not reachable. Check the address, that the PC is on, that the firewall allows 3389, and that enable-remoteapp.reg has been run."))
            }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(true)
            case .failed, .cancelled: finish(false)
            default: break
            }
        }
        connection.start(queue: .global(qos: .utility))
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { finish(false) }
    }

    @objc private func scanHint() {
        // The connect window already has Find on Network; this only points to it.
        let alert = NSAlert()
        alert.messageText = L("Don't know that PC's address?")
        alert.informativeText = L("After Start Connecting, press Find on Network in the connect window; it scans the local network for PCs with port 3389 open.")
        alert.addButton(withTitle: L("OK"))
        alert.runModal()
    }

    private func open(_ string: String) {
        if let url = URL(string: string) { NSWorkspace.shared.open(url) }
    }
}

enum FirstRun {
    static let completedKey = "firstRunCompleted"

    static var needed: Bool { !UserDefaults.standard.bool(forKey: completedKey) }
}
