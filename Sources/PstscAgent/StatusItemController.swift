import AppKit

/// The menu bar icon. Its menu is rebuilt every time it opens, so it always shows live state
/// (connection and latency in the first line).
final class StatusItemController: NSObject, NSMenuDelegate {
    /// Builds the menu's items. Set before the user can click the icon.
    var menuBuilder: (() -> NSMenu)? {
        didSet { rebuild(menu) }
    }
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()

    override init() {
        super.init()
        item.autosaveName = "remoteapps.status"
        menu.delegate = self
        // AppKit does not open an empty menu (and then never asks the delegate to fill it), so
        // the menu always holds at least the current items.
        rebuild(menu)
        item.menu = menu
        item.button?.imagePosition = .imageOnly
        update(state: .idle, connected: false)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild(menu)
    }

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()
        let fresh = menuBuilder?() ?? NSMenu()
        for child in fresh.items {
            fresh.removeItem(child)
            menu.addItem(child)
        }
        if menu.items.isEmpty {
            let placeholder = NSMenuItem(title: L("Not connected"), action: nil, keyEquivalent: "")
            placeholder.isEnabled = false
            menu.addItem(placeholder)
        }
    }

    /// A monochrome template symbol, so macOS colours it like every other menu bar icon (white on
    /// a dark menu bar, black on a light one). Only a problem changes the symbol; a dimmed icon
    /// read as empty.
    func update(state: ConnectionWatchdog.State, connected: Bool) {
        guard let button = item.button else { return }
        let symbol: String
        let tip: String
        switch state {
        case .reachable(let ms):
            symbol = "macwindow.on.rectangle"
            tip = connected ? L("Remote PC connected · %d ms", ms) : L("Remote PC reachable · %d ms", ms)
        case .checking:
            symbol = "macwindow.on.rectangle"
            tip = L("Checking the remote PC…")
        case .unreachable:
            symbol = "exclamationmark.triangle"
            tip = L("Can't reach the remote PC")
        case .idle:
            symbol = "macwindow.on.rectangle"
            tip = L("Not connected")
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        image?.isTemplate = true
        button.image = image
        button.title = ""
        button.contentTintColor = nil
        button.appearsDisabled = false
        button.toolTip = tip
        button.setAccessibilityLabel(tip)
    }
}
