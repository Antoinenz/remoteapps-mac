import AppKit

/// Remembers where each remote program was on the Mac last time it was open, per PC.
/// Windows itself remembers its own positions after a reconnect, but those are desktop
/// coordinates; the Mac-side frame (including moves to a second display) is what users notice.
final class WindowLayoutStore {
    private static let defaultsKey = "windowLayouts"
    private static let limit = 400
    private let prefix: String

    init(host: String) {
        prefix = host.trimmingCharacters(in: .whitespaces).lowercased() + "|"
    }

    private static func key(for title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func frame(for title: String) -> NSRect? {
        guard !title.isEmpty,
              let all = UserDefaults.standard.dictionary(forKey: Self.defaultsKey),
              let numbers = all[prefix + Self.key(for: title)] as? [Double], numbers.count == 4 else { return nil }
        return Self.pullIntoView(NSRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]))
    }

    /// After unplugging a display or changing resolution, a saved position can lie entirely off
    /// screen: the window can't be dragged, or doesn't appear at all. Pull it into the visible area
    /// of the nearest screen, keeping its size and moving it just far enough.
    static func pullIntoView(_ rect: NSRect) -> NSRect {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return rect }
        // Leave it if it overlaps a screen enough: a window poking out is where the user put it.
        let enough = rect.insetBy(dx: rect.width * 0.15, dy: 0).size
        for screen in screens {
            let overlap = screen.visibleFrame.intersection(rect)
            if !overlap.isNull && overlap.width >= min(enough.width, 120) && overlap.height >= 60 {
                return rect
            }
        }
        // Pick the screen nearest its centre and move the whole window onto it.
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let target = screens.min { a, b in
            hypot(a.frame.midX - center.x, a.frame.midY - center.y)
                < hypot(b.frame.midX - center.x, b.frame.midY - center.y)
        } ?? screens[0]
        let visible = target.visibleFrame
        var fixed = rect
        fixed.size.width = min(rect.width, visible.width)
        fixed.size.height = min(rect.height, visible.height)
        fixed.origin.x = min(max(rect.minX, visible.minX), visible.maxX - fixed.width)
        fixed.origin.y = min(max(rect.minY, visible.minY), visible.maxY - fixed.height)
        return fixed
    }

    func store(_ frame: NSRect, title: String) {
        guard !title.isEmpty, frame.width >= 160, frame.height >= 80 else { return }
        var all = UserDefaults.standard.dictionary(forKey: Self.defaultsKey) ?? [:]
        all[prefix + Self.key(for: title)] = [frame.origin.x, frame.origin.y, frame.width, frame.height]
        // Old PCs and long-gone documents should not grow this forever.
        if all.count > Self.limit {
            for key in all.keys.filter({ $0.hasPrefix(prefix) }).prefix(all.count - Self.limit) {
                all.removeValue(forKey: key)
            }
        }
        UserDefaults.standard.set(all, forKey: Self.defaultsKey)
    }
}
