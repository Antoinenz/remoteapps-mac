import AppKit

/// remoteapps → Settings… (⌘,). Options that change how windows and video behave.
final class SettingsWindowController: NSWindowController {
    /// Called when an option that only applies to new connections changes.
    var onConnectionOptionChanged: (() -> Void)?

    private let resizePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private let videoBox = NSButton(checkboxWithTitle: L("Smooth video (H.264)"), target: nil, action: nil)
    private let sharpBox = NSButton(checkboxWithTitle: L("Sharp text on Retina displays"), target: nil, action: nil)
    private let statsBox = NSButton(checkboxWithTitle: L("Record performance details in the log"), target: nil, action: nil)

    enum Key {
        static let smoothVideo = "smoothVideo"
        static let sharpText = "sharpText"
    }

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [Key.smoothVideo: true, Key.sharpText: true])
    }

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 460),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = L("Settings")
        super.init(window: window)

        for style in ResizeStyle.allCases {
            resizePopUp.addItem(withTitle: style.title)
            resizePopUp.lastItem?.representedObject = style.rawValue
        }
        resizePopUp.target = self
        resizePopUp.action = #selector(resizeChanged)

        videoBox.target = self
        videoBox.action = #selector(videoChanged)
        sharpBox.target = self
        sharpBox.action = #selector(sharpChanged)
        statsBox.target = self
        statsBox.action = #selector(statsChanged)

        let grid = NSGridView(views: [
            [label(L("Resizing windows:")), resizePopUp],
            [NSGridCell.emptyContentView, note(L("Automatic resizes live, and shows only an outline while dragging when the connection is slow."))],
            [label(L("Video:")), videoBox],
            [NSGridCell.emptyContentView, note(L("Windows sends video and animation as an H.264 stream instead of still pictures. Turn this off if video looks wrong. Applies from the next connection."))],
            [NSGridCell.emptyContentView, note(L("Windows sends at most 30 frames a second unless smooth-video.reg (in the remote folder of the repository) is imported on the PC."))],
            [label(L("Resolution:")), sharpBox],
            [NSGridCell.emptyContentView, note(L("Windows draws at the full Retina resolution. Turned off, it sends a quarter of the pixels: text is softer, but scrolling and video need much less work on both computers. Applies from the next connection."))],
            [label(L("Troubleshooting:")), statsBox],
            [NSGridCell.emptyContentView, note(L("Every 5 seconds, writes frame times, network round trip and delay to the log, to find out where lag comes from. Save Diagnostics… collects the log."))],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 6
        grid.columnSpacing = 10
        grid.row(at: 2).topPadding = 14
        grid.row(at: 5).topPadding = 14
        grid.row(at: 7).topPadding = 14
        grid.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
        ])
        window.contentView = content
        load()
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func showWindow(_ sender: Any?) {
        load()
        super.showWindow(sender)
        NSApp.activate()
    }

    private func load() {
        let defaults = UserDefaults.standard
        resizePopUp.selectItem(at: ResizeStyle.allCases.firstIndex(of: .current) ?? 0)
        videoBox.state = defaults.bool(forKey: Key.smoothVideo) ? .on : .off
        sharpBox.state = defaults.bool(forKey: Key.sharpText) ? .on : .off
        statsBox.state = defaults.bool(forKey: PerfStats.defaultsKey) ? .on : .off
    }

    private func label(_ text: String) -> NSTextField {
        NSTextField(labelWithString: text)
    }

    private func note(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.textColor = .secondaryLabelColor
        field.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
        return field
    }

    @objc private func resizeChanged() {
        UserDefaults.standard.set(resizePopUp.selectedItem?.representedObject as? String, forKey: ResizeStyle.defaultsKey)
    }

    @objc private func sharpChanged() {
        UserDefaults.standard.set(sharpBox.state == .on, forKey: Key.sharpText)
        onConnectionOptionChanged?()
    }

    @objc private func statsChanged() {
        UserDefaults.standard.set(statsBox.state == .on, forKey: PerfStats.defaultsKey)
        PerfStats.shared.setEnabled(statsBox.state == .on)
    }

    @objc private func videoChanged() {
        UserDefaults.standard.set(videoBox.state == .on, forKey: Key.smoothVideo)
        onConnectionOptionChanged?()
    }
}
