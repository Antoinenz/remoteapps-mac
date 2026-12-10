import AppKit
import Carbon
import QuartzCore
import PstscRDP

/// A borderless Mac window showing one remote window. Windows draws its own title bar,
/// so the whole remote window is content and every click goes to the remote side.
final class RemoteAppWindow: NSWindow {
    let remoteId: UInt32
    private(set) var info: RemoteWindowInfo
    let remoteView: RemoteContentView
    private let session: RDPSession
    /// Whether the window was ever put on screen; only the first appearance takes focus.
    var hasBeenShown = false
    /// Set once the shared desktop framebuffer was freshly painted inside this window. Some apps
    /// (Steam, Explorer) never get their own GFX surface and are drawn there instead.
    var hasFreshDesktopPixels = false
    /// While the user drags the window locally, server position updates must not move it.
    var isLocallyMoving = false
    /// Frame we reported after a local move; older server updates arriving meanwhile are ignored.
    private var reportedFrame: (frame: CGRect, until: Date)?
    /// The user finished dragging or resizing this window on the Mac.
    var onFrameCommitted: ((RemoteAppWindow) -> Void)?
    /// Where the window was before it was expanded to fill the screen.
    private var frameBeforeZoom: NSRect?
    /// Set by the per-program profile or the window menu; kept apart from `level` because the
    /// server's window updates reset the level on every change.
    private(set) var isPinned = false
    private var lastPaint: CFTimeInterval = 0
    private var deferredPaint: DispatchWorkItem?

    init(info: RemoteWindowInfo, session: RDPSession) {
        remoteId = info.id
        self.info = info
        self.session = session
        remoteView = RemoteContentView(session: session)
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)

        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        // Clear, not black: the server announces a new size before the resized surface arrives, and
        // the part the surface doesn't cover yet would otherwise show as a black bar at the edge.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        contentView = remoteView
        update(info)
    }

    /// Popups may take the keyboard too (typing into the Start menu's search box); keys go to the
    /// remote session as a whole, and popups never send a RAIL activate, which would close them.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { !info.isPopup }

    func update(_ info: RemoteWindowInfo) {
        // While the user drags locally, the window frame and the server's frame disagree; keeping
        // the old info means the surface crop still matches what is on screen.
        if isLocallyMoving { return }
        self.info = info
        title = info.title
        level = info.isPopup ? .popUpMenu : (isPinned ? .floating : .normal)
        hasShadow = !info.isLayered
        if let reported = reportedFrame {
            if info.frame == reported.frame || Date() > reported.until {
                reportedFrame = nil
            } else {
                return // a stale position from before our move report
            }
        }
        let frame = Self.macFrame(forDesktopRect: info.frame)
        if frame != self.frame {
            setFrame(frame, display: false)
        }
    }

    /// Drags or resizes the window on the Mac until the mouse button is released and returns the
    /// new visible frame in desktop coordinates. type: 1–8 resize edges, 9 move (RAIL_WMSZ_*).
    func trackLocalMoveSize(type: UInt16) -> CGRect {
        let startMouse = NSEvent.mouseLocation
        let start = frame
        let minimum = NSSize(width: 120, height: 60)
        isLocallyMoving = true
        trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration,
                    mode: .eventTracking) { event, stop in
            guard let event else { return }
            let dx = NSEvent.mouseLocation.x - startMouse.x
            let dy = NSEvent.mouseLocation.y - startMouse.y
            var f = start
            switch type {
            case 9:
                f.origin.x += dx
                f.origin.y += dy
            default:
                // Windows edges; Mac y grows upward, so "top" is maxY.
                if [1, 4, 7].contains(type) { f.origin.x = min(start.minX + dx, start.maxX - minimum.width); f.size.width = start.maxX - f.origin.x }
                if [2, 5, 8].contains(type) { f.size.width = max(start.width + dx, minimum.width) }
                if [3, 4, 5].contains(type) { f.size.height = max(start.height + dy, minimum.height) }
                if [6, 7, 8].contains(type) {
                    f.origin.y = min(start.minY + dy, start.maxY - minimum.height)
                    f.size.height = start.maxY - f.origin.y
                }
            }
            self.setFrame(f, display: false)
            if event.type == .leftMouseUp { stop.pointee = true }
        }
        isLocallyMoving = false
        let desktop = Self.desktopRect(forMacFrame: frame)
        reportedFrame = (desktop, Date().addingTimeInterval(1.5))
        onFrameCommitted?(self)
        return desktop
    }

    /// Resizes the window with a drag started on the Mac (the remote resize border is invisible and
    /// sits outside this window, so it cannot be grabbed), then tells the server the new frame.
    /// type: 1–8 resize edges, same RAIL_WMSZ_* values the server uses.
    func beginLocalResize(type: UInt16) {
        guard NSEvent.pressedMouseButtons & 1 != 0 else { return }
        let info = self.info
        // A window maximized in Windows refuses size changes. On a Mac any window edge resizes, so
        // restore it first; the new frame sent after the drag then applies to the restored window.
        let wasMaximized = info.showState == RemoteWindowInfo.showMaximized
        let visible = trackLocalMoveSize(type: type)
        if wasMaximized { session.command(windowId: remoteId, RDPSession.commandRestore) }
        let left = info.frame.minX - info.origin.x
        let top = info.frame.minY - info.origin.y
        let right = info.origin.x + info.windowSize.width - info.frame.maxX
        let bottom = info.origin.y + info.windowSize.height - info.frame.maxY
        let whole = CGRect(x: visible.minX - left, y: visible.minY - top,
                           width: visible.width + left + right, height: visible.height + top + bottom)
        session.moveWindow(remoteId, to: whole)
    }

    /// Uses the window's own GFX surface when the server sends one, else the shared desktop framebuffer.
    /// `minimumInterval` throttles programs that do not need every frame (see AppProfile). The
    /// last update inside the interval is not dropped: it is drawn once the interval is over, so
    /// a window never stays stuck on a half-drawn frame.
    func refresh(from session: RDPSession, minimumInterval: TimeInterval = 0) {
        if minimumInterval > 0 {
            let elapsed = CACurrentMediaTime() - lastPaint
            if elapsed < minimumInterval {
                scheduleDeferredPaint(after: minimumInterval - elapsed)
                return
            }
        }
        deferredPaint?.cancel()
        deferredPaint = nil
        lastPaint = CACurrentMediaTime()
        if let surface = session.surface(for: remoteId) {
            // Windows draws its own rounded corners and shadows into ARGB surfaces (Chrome's
            // bubbles, Windows 11 menus); drawn opaque, that area showed as a black frame.
            let alpha = info.isLayered || surface.hasAlpha
            if alpha && hasShadow { hasShadow = false }
            remoteView.showSurface(surface, crop: info.surfaceCrop, alpha: alpha)
        } else {
            remoteView.show(session.frames.image(of: info.frame))
        }
    }

    private func scheduleDeferredPaint(after delay: TimeInterval) {
        guard deferredPaint == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.deferredPaint = nil
            guard self.isVisible else { return }
            self.refresh(from: self.session)
        }
        deferredPaint = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: Coordinate mapping (remote desktop = primary screen, 1 pixel = 1 point)

    static var primaryScreenFrame: CGRect {
        DisplayScale.primaryFrame ?? NSScreen.screens.first?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    /// Moves the window to a Mac frame saved from a previous connection and tells the server,
    /// so Windows' idea of where the window is matches what the user sees.
    @discardableResult
    func restoreFrame(_ saved: NSRect) -> Bool {
        guard !info.isPopup, saved.width >= 160, saved.height >= 80,
              NSScreen.screens.contains(where: { $0.visibleFrame.intersects(saved) }) else { return false }
        setFrame(saved, display: false)
        let visible = Self.desktopRect(forMacFrame: saved)
        let left = info.frame.minX - info.origin.x
        let top = info.frame.minY - info.origin.y
        let right = info.origin.x + info.windowSize.width - info.frame.maxX
        let bottom = info.origin.y + info.windowSize.height - info.frame.maxY
        let whole = CGRect(x: visible.minX - left, y: visible.minY - top,
                           width: visible.width + left + right, height: visible.height + top + bottom)
        // update(_:) compares against the server's visible frame, so remember the visible part here;
        // `whole` (with the invisible borders) never matched, and the window snapped back later.
        reportedFrame = (visible, Date().addingTimeInterval(1.5))
        session.moveWindow(remoteId, to: whole)
        return true
    }

    // MARK: Mac-side window controls

    /// Fill the screen (keeping room for the menu bar and Dock) or go back to the old frame.
    func toggleZoom() {
        guard !info.isPopup else { return }
        if let saved = frameBeforeZoom {
            frameBeforeZoom = nil
            restoreFrame(saved)
        } else if let screen = screen ?? NSScreen.main {
            frameBeforeZoom = frame
            restoreFrame(screen.visibleFrame)
        }
    }

    /// Keep this remote window above everything else on the Mac, including other apps.
    func togglePinned() {
        setPinned(!isPinned)
    }

    func setPinned(_ pinned: Bool) {
        isPinned = pinned
        if !info.isPopup { level = pinned ? .floating : .normal }
    }

    /// Moves the window to the next display, keeping roughly the same spot on that screen.
    func moveToNextDisplay() {
        let screens = NSScreen.screens
        guard screens.count > 1, let current = screen ?? NSScreen.main,
              let index = screens.firstIndex(of: current) else { return }
        let target = screens[(index + 1) % screens.count]
        let relX = (frame.midX - current.frame.midX) / current.frame.width
        let relY = (frame.midY - current.frame.midY) / current.frame.height
        var moved = frame
        moved.origin.x = target.frame.midX + relX * target.frame.width - moved.width / 2
        moved.origin.y = target.frame.midY + relY * target.frame.height - moved.height / 2
        // Do not leave part of it outside the target display.
        let visible = target.visibleFrame
        moved.origin.x = min(max(moved.minX, visible.minX), visible.maxX - moved.width)
        moved.origin.y = min(max(moved.minY, visible.minY), visible.maxY - moved.height)
        restoreFrame(moved)
    }

    static func desktopRect(forMacFrame f: NSRect) -> CGRect {
        let screen = primaryScreenFrame
        let s = DisplayScale.value
        return CGRect(x: (f.minX - screen.minX) * s, y: (screen.maxY - f.maxY) * s,
                      width: f.width * s, height: f.height * s).integral
    }

    static func macFrame(forDesktopRect r: CGRect) -> NSRect {
        let screen = primaryScreenFrame
        let s = DisplayScale.value
        return NSRect(x: screen.minX + r.minX / s, y: screen.maxY - r.maxY / s,
                      width: r.width / s, height: r.height / s)
    }

    static func desktopPoint(forScreenPoint p: NSPoint) -> CGPoint {
        let screen = primaryScreenFrame
        let s = DisplayScale.value
        return CGPoint(x: ((p.x - screen.minX) * s).rounded(.down),
                       y: ((screen.maxY - p.y) * s).rounded(.down))
    }
}

/// Draws the remote pixels and forwards mouse and keyboard input to the session.
final class RemoteContentView: NSView, NSTextInputClient {
    /// Turns a point in this view's coordinates into remote desktop pixels.
    typealias PointMapper = (_ viewPoint: NSPoint, _ view: NSView) -> CGPoint

    private let session: RDPSession
    private let mapPoint: PointMapper
    private var trackingArea: NSTrackingArea?
    private var scrollRemainderX: CGFloat = 0
    private var scrollRemainderY: CGFloat = 0
    /// Thickness of the Mac-side resize band inside each window edge.
    private static let resizeBand: CGFloat = 8
    /// Text the Mac input method is composing right now (nil when not composing).
    private var markedText: NSMutableAttributedString?
    /// Screen point of the last click: where the IME candidate window should appear, since the
    /// remote side never tells us where the text caret is.
    private var lastClickScreenPoint: NSPoint?
    private var cursorObserver: NSObjectProtocol?
    /// Latest full-window image, drawn into the view's backing store so that only the damaged
    /// region is re-composited instead of uploading the whole window to the GPU every frame.
    private var frameImage: CGImage?
    private var redrawWholeView = true
    /// Crop the current image was built for; a change means the window/surface was resized.
    private var lastCrop: CGRect = .null

    /// RemoteApp windows: the view sits where the remote window is, so map through screen coordinates.
    static let screenMapper: PointMapper = { point, view in
        guard let window = view.window else { return .zero }
        let inWindow = view.convert(point, to: nil)
        return RemoteAppWindow.desktopPoint(forScreenPoint: window.convertPoint(toScreen: inWindow))
    }

    init(session: RDPSession, scalesToFit: Bool = false, mapPoint: @escaping PointMapper = RemoteContentView.screenMapper) {
        self.session = session
        self.mapPoint = mapPoint
        super.init(frame: .zero)
        wantsLayer = true
        cursorObserver = NotificationCenter.default.addObserver(forName: .remoteCursorChanged,
                                                                object: nil, queue: .main) { [weak self] _ in
            guard let self, let window = self.window else { return }
            window.invalidateCursorRects(for: self)
        }
    }

    deinit {
        if let cursorObserver { NotificationCenter.default.removeObserver(cursorObserver) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Paints the whole window (desktop-framebuffer windows and window resizes).
    func show(_ image: CGImage?) {
        guard let image else { return }
        let started = CACurrentMediaTime()
        frameImage = image
        // A different pixel source (desktop framebuffer vs GFX surface) invalidates everything
        // painted before; a partial redraw would leave the old source visible around the damage.
        redrawWholeView = true
        lastCrop = .null
        needsDisplay = true
        PerfStats.shared.recordShow(CACurrentMediaTime() - started)
    }

    /// Paints a GFX surface. The window keeps its backing store from frame to frame, so marking
    /// just the changed rectangle makes Core Animation re-composite only that part; the full
    /// window image is still current for exposure redraws.
    func showSurface(_ store: FrameStore, crop: CGRect, alpha: Bool) {
        let started = CACurrentMediaTime()
        let dirty = store.takeDirty()
        let cropChanged = crop != lastCrop
        // Frames with no new pixels (present, focus changes) must not rebuild or repaint anything.
        if dirty.isNull && !cropChanged && !redrawWholeView && frameImage != nil { return }
        guard let image = store.image(of: crop, alpha: alpha) else { return }
        frameImage = image
        lastCrop = crop

        let s = DisplayScale.value
        let r = dirty.integral.intersection(crop)
        // The view may still be at the old size while the server reports a new surface, and
        // layered windows blend, so a partial repaint is only safe at matching sizes and opaque.
        let sizeMatches = abs(crop.width / s - bounds.width) < 0.5 && abs(crop.height / s - bounds.height) < 0.5
        if redrawWholeView || alpha || cropChanged || !sizeMatches || r.isEmpty
            || r.width * r.height >= crop.width * crop.height * 0.5 {
            redrawWholeView = false
            needsDisplay = true
        } else {
            // Remote pixels count from the top; the view's own coordinates count from the bottom.
            let local = r.offsetBy(dx: -crop.minX, dy: -crop.minY)
            setNeedsDisplay(NSRect(x: local.minX / s, y: crop.height / s - (local.minY + local.height) / s,
                                   width: local.width / s, height: local.height / s))
        }
        PerfStats.shared.recordShow(CACurrentMediaTime() - started)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        redrawWholeView = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image = frameImage, let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Replace pixels instead of blending over them: the old frame is still underneath.
        ctx.clear(dirtyRect)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: bounds)
        PerfStats.shared.recordPresented()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: Mouse

    private func desktopPoint(_ event: NSEvent) -> CGPoint {
        mapPoint(convert(event.locationInWindow, from: nil), self)
    }

    override func mouseMoved(with event: NSEvent) { session.mouseMove(to: desktopPoint(event)) }
    override func mouseDragged(with event: NSEvent) { session.mouseMove(to: desktopPoint(event)) }
    override func rightMouseDragged(with event: NSEvent) { session.mouseMove(to: desktopPoint(event)) }
    override func otherMouseDragged(with event: NSEvent) { session.mouseMove(to: desktopPoint(event)) }

    override func mouseDown(with event: NSEvent) {
        if let type = resizeEdge(at: convert(event.locationInWindow, from: nil)),
           let window = window as? RemoteAppWindow {
            window.beginLocalResize(type: type)
            return
        }
        lastClickScreenPoint = window?.convertPoint(toScreen: event.locationInWindow)
        let p = desktopPoint(event)
        session.mouseMove(to: p)
        session.mouseButton(PSTSC_MOUSE_LEFT, down: true, at: p)
    }

    /// Which resize edge the point touches (RAIL_WMSZ_* numbering), if any.
    private func resizeEdge(at p: NSPoint) -> UInt16? {
        let band = Self.resizeBand
        let left = p.x < band
        let right = p.x > bounds.width - band
        let bottom = p.y < band
        let top = p.y > bounds.height - band
        // Corners are easier to grab: twice the band along both edges.
        let nearLeft = p.x < band * 2, nearRight = p.x > bounds.width - band * 2
        let nearBottom = p.y < band * 2, nearTop = p.y > bounds.height - band * 2
        if (left || top) && nearLeft && nearTop { return 4 }
        if (right || top) && nearRight && nearTop { return 5 }
        if (left || bottom) && nearLeft && nearBottom { return 7 }
        if (right || bottom) && nearRight && nearBottom { return 8 }
        switch (left, right, top, bottom) {
        case (true, _, true, _): return 4
        case (_, true, true, _): return 5
        case (true, _, _, true): return 7
        case (_, true, _, true): return 8
        case (true, _, _, _): return 1
        case (_, true, _, _): return 2
        case (_, _, true, _): return 3
        case (_, _, _, true): return 6
        default: return nil
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        // Base cursor: whatever shape the remote side last set. Edge rects below override it.
        addCursorRect(bounds, cursor: RemoteCursorStore.shared.cursor)
        let band = Self.resizeBand
        let w = bounds.width, h = bounds.height
        // Edges first, then corners on top (later rects win where they overlap).
        let rects: [(NSRect, NSCursor)] = [
            (NSRect(x: 0, y: 0, width: band, height: h), Self.resizeCursor(.left, fallback: .resizeLeftRight)),
            (NSRect(x: w - band, y: 0, width: band, height: h), Self.resizeCursor(.right, fallback: .resizeLeftRight)),
            (NSRect(x: 0, y: 0, width: w, height: band), Self.resizeCursor(.bottom, fallback: .resizeUpDown)),
            (NSRect(x: 0, y: h - band, width: w, height: band), Self.resizeCursor(.top, fallback: .resizeUpDown)),
            (NSRect(x: 0, y: 0, width: band * 2, height: band * 2), Self.resizeCursor(.bottomLeft, fallback: .crosshair)),
            (NSRect(x: w - band * 2, y: 0, width: band * 2, height: band * 2), Self.resizeCursor(.bottomRight, fallback: .crosshair)),
            (NSRect(x: 0, y: h - band * 2, width: band * 2, height: band * 2), Self.resizeCursor(.topLeft, fallback: .crosshair)),
            (NSRect(x: w - band * 2, y: h - band * 2, width: band * 2, height: band * 2), Self.resizeCursor(.topRight, fallback: .crosshair)),
        ]
        for (rect, cursor) in rects { addCursorRect(rect, cursor: cursor) }
    }

    private enum Edge { case left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight }

    /// The system's own window-resize cursors (macOS 15+), so edges and corners look like any Mac window.
    private static func resizeCursor(_ edge: Edge, fallback: NSCursor) -> NSCursor {
        guard #available(macOS 15.0, *) else { return fallback }
        let position: NSCursor.FrameResizePosition
        switch edge {
        case .left: position = .left
        case .right: position = .right
        case .top: position = .top
        case .bottom: position = .bottom
        case .topLeft: position = .topLeft
        case .topRight: position = .topRight
        case .bottomLeft: position = .bottomLeft
        case .bottomRight: position = .bottomRight
        }
        return NSCursor.frameResize(position: position, directions: .all)
    }

    override func mouseUp(with event: NSEvent) { session.mouseButton(PSTSC_MOUSE_LEFT, down: false, at: desktopPoint(event)) }

    override func rightMouseDown(with event: NSEvent) {
        let p = desktopPoint(event)
        session.mouseMove(to: p)
        session.mouseButton(PSTSC_MOUSE_RIGHT, down: true, at: p)
    }

    override func rightMouseUp(with event: NSEvent) { session.mouseButton(PSTSC_MOUSE_RIGHT, down: false, at: desktopPoint(event)) }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return }
        session.mouseButton(PSTSC_MOUSE_MIDDLE, down: true, at: desktopPoint(event))
    }

    override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { return }
        session.mouseButton(PSTSC_MOUSE_MIDDLE, down: false, at: desktopPoint(event))
    }

    override func scrollWheel(with event: NSEvent) {
        let p = desktopPoint(event)
        // Windows: 120 units per notch. Trackpads report points, wheels report lines.
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 4 : 40
        scrollRemainderY += event.scrollingDeltaY * scale
        scrollRemainderX += -event.scrollingDeltaX * scale
        let dy = Int(scrollRemainderY), dx = Int(scrollRemainderX)
        if dy != 0 {
            session.mouseWheel(horizontal: false, delta: dy, at: p)
            scrollRemainderY -= CGFloat(dy)
        }
        if dx != 0 {
            session.mouseWheel(horizontal: true, delta: dx, at: p)
            scrollRemainderX -= CGFloat(dx)
        }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        if usesInputMethod(for: event) {
            interpretKeyEvents([event])
            return
        }
        KeyboardBridge.shared.key(event, down: true, session: session)
    }

    override func keyUp(with event: NSEvent) {
        if hasMarkedText() { return }
        KeyboardBridge.shared.key(event, down: false, session: session)
    }

    override func flagsChanged(with event: NSEvent) { KeyboardBridge.shared.flagsChanged(event, session: session) }

    /// Plain typing goes through the Mac input method while a CJK input source is selected: the
    /// Mac composes Pinyin/Sogou locally and the finished text is sent as Unicode keys (the remote
    /// side has no matching IME state). Shortcuts and Latin layouts keep going as raw key codes.
    private func usesInputMethod(for event: NSEvent) -> Bool {
        if hasMarkedText() { return true }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        return Self.cjkInputSourceSelected
    }

    private static var cjkInputSourceSelected: Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return false }
        let id = (Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String).lowercased()
        return id.contains("inputmethod") || id.contains("pinyin") || id.contains("sogou")
            || id.contains("wubi") || id.contains("zhuyin") || id.contains("bopomofo")
            || id.contains("cangjie") || id.contains("hangul") || id.contains("kana")
    }

    // MARK: NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        markedText = nil
        for unit in text.utf16 {
            session.unicodeKey(unit, down: true)
            session.unicodeKey(unit, down: false)
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let text = (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
        markedText = NSMutableAttributedString(string: text)
    }

    func unmarkText() { markedText = nil }

    func hasMarkedText() -> Bool { markedText != nil }

    func markedRange() -> NSRange {
        guard let markedText else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: 0, length: markedText.length)
    }

    func selectedRange() -> NSRange { NSRange(location: markedText?.length ?? 0, length: 0) }

    func attributedSubstring(forProposedRange range: NSRange,
                             actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    /// Where the candidate window goes: just below the point the user last clicked, which is as
    /// close to the text caret as we can tell without the remote side reporting one.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let anchor = lastClickScreenPoint ?? NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var y = anchor.y - 30
        if y < visible.minY + 24 { y = anchor.y + 10 }
        let x = min(max(anchor.x, visible.minX + 4), visible.maxX - 240)
        return NSRect(x: x, y: y, width: 1, height: 22)
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(deleteBackward(_:)): KeyboardBridge.shared.tap(51, session: session)
        case #selector(deleteForward(_:)): KeyboardBridge.shared.tap(117, session: session)
        case #selector(insertNewline(_:)): KeyboardBridge.shared.tap(36, session: session)
        case #selector(insertTab(_:)): KeyboardBridge.shared.tap(48, session: session)
        case #selector(insertBacktab(_:)): KeyboardBridge.shared.tap(48, session: session)
        case #selector(moveUp(_:)): KeyboardBridge.shared.tap(126, session: session)
        case #selector(moveDown(_:)): KeyboardBridge.shared.tap(125, session: session)
        case #selector(moveLeft(_:)): KeyboardBridge.shared.tap(123, session: session)
        case #selector(moveRight(_:)): KeyboardBridge.shared.tap(124, session: session)
        case #selector(cancelOperation(_:)): KeyboardBridge.shared.tap(53, session: session)
        default: break
        }
    }

    /// Command shortcuts go to the remote side (as Ctrl) instead of this app's menus, except Cmd+Q.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, event.type == .keyDown else { return false }
        if event.modifierFlags.contains(.command) && event.keyCode == KeyboardBridge.keyQ { return false }
        KeyboardBridge.shared.key(event, down: true, session: session)
        return true
    }
}
