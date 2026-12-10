import AppKit

/// The menu bar icon: whether the Windows PC is connected, at a glance. The menu is rebuilt each
/// time it opens, so it always shows live state (including latency).
final class StatusItemController: NSObject, NSMenuDelegate {
    var menuBuilder: (() -> NSMenu)?
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    override init() {
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        item.button?.imagePosition = .imageOnly
        update(state: .idle, connected: false)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let menuBuilder else { return }
        let fresh = menuBuilder()
        for child in fresh.items {
            fresh.removeItem(child)
            menu.addItem(child)
        }
    }

    /// A monochrome template symbol, so macOS colours it like every other menu bar icon (white on
    /// a dark menu bar, black on a light one). Colour and text in the menu bar went wrong: the
    /// latency was drawn in black on dark menu bars. Latency is in the menu's first line instead.
    func update(state: ConnectionWatchdog.State, connected: Bool) {
        guard let button = item.button else { return }
        let symbol: String
        let dimmed: Bool
        let tip: String
        switch state {
        case .reachable(let ms):
            symbol = "desktopcomputer"
            dimmed = !connected
            tip = connected ? L("Remote PC connected · %d ms", ms) : L("Remote PC reachable · %d ms", ms)
        case .checking:
            symbol = "desktopcomputer"
            dimmed = true
            tip = L("Checking the remote PC…")
        case .unreachable:
            symbol = "desktopcomputer.trianglebadge.exclamationmark"
            dimmed = false
            tip = L("Can't reach the remote PC")
        case .idle:
            symbol = "desktopcomputer"
            dimmed = true
            tip = L("Not connected")
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        image?.isTemplate = true
        button.image = image
        button.title = ""
        button.contentTintColor = nil
        button.appearsDisabled = dimmed
        button.toolTip = tip
        button.setAccessibilityLabel(tip)
    }
}
