import AppKit
import Carbon
import IOSurface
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
    /// During a live resize the server's new sizes are taken in (so the content follows), but its
    /// positions are not (the Mac frame is what the user is dragging).
    private var isLiveResizing = false
    private var liveLastSent = CGRect.null
    private var livePending: CGRect?
    private var liveTimer: DispatchWorkItem?
    private var liveReplies = 0
    private var liveReplyTotal: CFTimeInterval = 0
    /// When the last live size went out, and whether the server has answered it yet.
    private var liveSentAt: CFTimeInterval = 0
    private var liveAwaitingReply = false
    /// How long the server takes to answer a size change (smoothed over drags), for automatic mode.
    private static var resizeLatency: CFTimeInterval = 0
    /// Frame we reported after a local move; older server updates arriving meanwhile are ignored.
    private var reportedFrame: (frame: CGRect, until: Date)?
    /// Where a drag started (window frame and mouse); moved when the window changes size mid-drag.
    private var dragStart = NSRect.zero
    private var dragStartMouse = NSPoint.zero
    /// A maximized window being dragged: Windows restores it, and the restored size is adopted
    /// under the mouse as soon as it arrives.
    private var restoringForDrag = false
    /// The last drag ended with the mouse at the top of a screen: maximize there, like Windows.
    private(set) var dragEndedInSnap = false
    /// The user finished dragging or resizing this window on the Mac.
    var onFrameCommitted: ((RemoteAppWindow) -> Void)?
    /// Where the window was before it was expanded to fill the screen.
    private var frameBeforeZoom: NSRect?
    /// Set by the per-program profile or the window menu; kept apart from `level` because the
    /// server's window updates reset the level on every change.
    private(set) var isPinned = false
    private var lastPaint: CFTimeInterval = 0
    private var deferredPaint: DispatchWorkItem?
    private var loggedAlpha: Bool?
    /// Times of recent server updates, to notice video or animation playing in the window.
    private var updateTimes: [CFTimeInterval] = []
    private var motionUntil: CFTimeInterval = 0

    /// True while the window is updating like a playing video (12+ updates a second), and for a
    /// few seconds after, so a short pause or buffering doesn't drop it back to throttled painting.
    var isShowingMotion: Bool { CACurrentMediaTime() < motionUntil }

    private func noteUpdate() {
        let now = CACurrentMediaTime()
        updateTimes.append(now)
        updateTimes.removeAll { now - $0 > 1 }
        if updateTimes.count >= 12 { motionUntil = now + 3 }
    }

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
        if isLiveResizing {
            if info.windowSize != self.info.windowSize, liveAwaitingReply {
                liveAwaitingReply = false
                let latency = CACurrentMediaTime() - liveSentAt
                Self.resizeLatency = Self.resizeLatency == 0 ? latency : Self.resizeLatency * 0.7 + latency * 0.3
                liveReplies += 1
                liveReplyTotal += latency
            }
            self.info = info
            // A size the drag reached while the server was busy goes out now, so the window
            // catches up even when the mouse has stopped moving.
            sendPendingLiveSize()
            return
        }
        if isLocallyMoving {
            if restoringForDrag && info.showState != RemoteWindowInfo.showMaximized {
                restoringForDrag = false
                self.info = info
                // Keep the grab point under the mouse: same share of the width, same distance
                // from the top.
                let mouse = NSEvent.mouseLocation
                let size = Self.macFrame(forDesktopRect: info.frame).size
                let share = frame.width > 0 ? (mouse.x - frame.minX) / frame.width : 0.5
                let fromTop = min(frame.maxY - mouse.y, size.height - 8)
                let restored = NSRect(x: mouse.x - share * size.width, y: mouse.y + fromTop - size.height,
                                      width: size.width, height: size.height)
                setFrame(restored, display: true)
                dragStart = restored
                dragStartMouse = mouse
            }
            return
        }
        self.info = info
        title = info.title
        level = info.isPopup ? .popUpMenu : (isPinned ? .floating : .normal)
        hasShadow = !info.isLayered && !info.isPopup
        if let reported = reportedFrame {
            if info.frame == reported.frame || Date() > reported.until {
                if info.frame != reported.frame {
                    // Shows in Save Diagnostics: Windows put the window somewhere else.
                    FileHandle.standardError.write(Data("[move] window \(remoteId) moved to \(reported.frame), Windows placed it at \(info.frame)\n".utf8))
                }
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
    /// live: called with the visible frame as it changes (live resizing). outline: leave the window
    /// alone and drag an outline instead, applied on release (for slow connections).
    func trackLocalMoveSize(type: UInt16, outline: Bool = false, live: ((CGRect) -> Void)? = nil) -> CGRect {
        dragStartMouse = NSEvent.mouseLocation
        dragStart = frame
        dragEndedInSnap = false
        let minimum = NSSize(width: 120, height: 60)
        let outlineWindow = outline ? ResizeOutlineWindow(frame: frame) : nil
        outlineWindow?.orderFront(nil)
        var snapPreview: ResizeOutlineWindow?
        isLocallyMoving = true
        var current = frame
        trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration,
                    mode: .eventTracking) { event, stop in
            guard let event else { return }
            let mouse = NSEvent.mouseLocation
            let start = self.dragStart
            let dx = mouse.x - self.dragStartMouse.x
            let dy = mouse.y - self.dragStartMouse.y
            var f = start
            switch type {
            case 9:
                f.origin.x += dx
                f.origin.y += dy
                // Mouse at the top edge of a screen: preview maximizing there, like Windows.
                // The menu bar strip counts, and the top edge of a screen with nothing above it;
                // a top edge shared with another display is just the way across.
                let snapScreen = NSScreen.screens.first { screen in
                    let f = screen.frame
                    guard mouse.x >= f.minX, mouse.x < f.maxX, mouse.y <= f.maxY + 1 else { return false }
                    let hasMenuBar = screen.visibleFrame.maxY < f.maxY - 1
                    if hasMenuBar && mouse.y >= screen.visibleFrame.maxY { return true }
                    let above = NSPoint(x: mouse.x, y: f.maxY + 2)
                    return mouse.y >= f.maxY - 4 && !NSScreen.screens.contains { $0.frame.contains(above) }
                }
                if let snapScreen, !self.info.isPopup {
                    let preview = snapPreview ?? ResizeOutlineWindow(frame: snapScreen.visibleFrame)
                    preview.setFrame(snapScreen.visibleFrame, display: true)
                    preview.orderFront(nil)
                    snapPreview = preview
                    self.dragEndedInSnap = true
                } else {
                    snapPreview?.orderOut(nil)
                    self.dragEndedInSnap = false
                }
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
            current = f
            if let outlineWindow {
                outlineWindow.setFrame(f, display: true)
            } else {
                self.setFrame(f, display: false)
                live?(Self.desktopRect(forMacFrame: f))
            }
            if event.type == .leftMouseUp { stop.pointee = true }
        }
        snapPreview?.orderOut(nil)
        outlineWindow?.orderOut(nil)
        if outline { setFrame(current, display: false) }
        isLocallyMoving = false
        restoringForDrag = false
        let desktop = Self.desktopRect(forMacFrame: frame)
        reportedFrame = (desktop, Date().addingTimeInterval(1.5))
        onFrameCommitted?(self)
        return desktop
    }

    /// Drags a window that is maximized in Windows: it is restored first (as on Windows) and its
    /// restored size is put under the mouse when the server reports it.
    func beginRestoringDrag() {
        restoringForDrag = true
    }

    /// The whole window (Windows' invisible resize borders included) for a visible frame, using
    /// the border sizes from `info`.
    private static func wholeRect(forVisible visible: CGRect, info: RemoteWindowInfo) -> CGRect {
        let left = info.frame.minX - info.origin.x
        let top = info.frame.minY - info.origin.y
        let right = info.origin.x + info.windowSize.width - info.frame.maxX
        let bottom = info.origin.y + info.windowSize.height - info.frame.maxY
        return CGRect(x: visible.minX - left, y: visible.minY - top,
                      width: visible.width + left + right, height: visible.height + top + bottom)
    }

    /// Resizes the window with a drag started on the Mac (the remote resize border is invisible and
    /// sits outside this window, so it cannot be grabbed), then tells the server the new frame.
    /// type: 1–8 resize edges, same RAIL_WMSZ_* values the server uses.
    func beginLocalResize(type: UInt16) {
        guard NSEvent.pressedMouseButtons & 1 != 0 else { return }
        let info = self.info
        // A window maximized in Windows refuses size changes. On a Mac any window edge resizes, so
        // restore it first; the new frame then applies to the restored window.
        let wasMaximized = info.showState == RemoteWindowInfo.showMaximized
        let style = ResizeStyle.current
        let live = style == .live || (style == .automatic && Self.resizeLatency < ResizeStyle.slowLatency)
        if live {
            if wasMaximized { session.command(windowId: remoteId, RDPSession.commandRestore) }
            isLiveResizing = true
            liveAwaitingReply = false
            liveLastSent = .null
            livePending = nil
            liveReplies = 0
            liveReplyTotal = 0
            let visible = trackLocalMoveSize(type: type) { [weak self] visible in
                guard let self else { return }
                self.livePending = Self.wholeRect(forVisible: visible, info: info)
                self.sendPendingLiveSize()
            }
            isLiveResizing = false
            livePending = nil
            liveTimer?.cancel()
            liveTimer = nil
            session.moveWindow(remoteId, to: Self.wholeRect(forVisible: visible, info: info))
            if liveReplies > 0 {
                FileHandle.standardError.write(Data(String(format: "[resize] %d live steps, server answered in %.0f ms on average\n",
                                                           liveReplies, liveReplyTotal / Double(liveReplies) * 1000).utf8))
            }
        } else {
            let visible = trackLocalMoveSize(type: type, outline: true)
            if wasMaximized { session.command(windowId: remoteId, RDPSession.commandRestore) }
            liveSentAt = CACurrentMediaTime()
            session.moveWindow(remoteId, to: Self.wholeRect(forVisible: visible, info: info))
        }
    }

    /// Sends the latest size of a live resize: about 60 a second at most, and not while the
    /// server is still busy with the previous one (unless it has gone quiet), so slow links
    /// don't pile up work. A size held back is sent by a timer or when the server answers.
    private func sendPendingLiveSize() {
        guard isLiveResizing, let whole = livePending else { return }
        guard whole != liveLastSent else { livePending = nil; return }
        let now = CACurrentMediaTime()
        let wait = max(1.0 / 60 - (now - liveSentAt), liveAwaitingReply ? 0.5 - (now - liveSentAt) : 0)
        if wait > 0 {
            if liveTimer == nil {
                let work = DispatchWorkItem { [weak self] in
                    self?.liveTimer = nil
                    self?.sendPendingLiveSize()
                }
                liveTimer = work
                // The main queue also runs during the drag's event-tracking loop.
                DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
            }
            return
        }
        livePending = nil
        liveLastSent = whole
        liveSentAt = now
        liveAwaitingReply = true
        session.moveWindow(remoteId, to: whole)
    }

    /// Uses the window's own GFX surface when the server sends one, else the shared desktop framebuffer.
    /// `minimumInterval` throttles programs that do not need every frame (see AppProfile). The
    /// last update inside the interval is not dropped: it is drawn once the interval is over, so
    /// a window never stays stuck on a half-drawn frame.
    func refresh(from session: RDPSession, minimumInterval: TimeInterval = 0) {
        noteUpdate()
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
            // Windows draws its own rounded corners and shadows (Chrome's menus and bubbles,
            // Windows 11 menus) as translucent pixels; the view finds out from the pixels themselves.
            let alpha = remoteView.showSurface(surface, crop: info.surfaceCrop, forceAlpha: surface.hasAlpha)
            // Popups (menus, tooltips) draw their own shadow; a Mac shadow around it looked doubled.
            if (info.isPopup || info.isLayered) && hasShadow { hasShadow = false }
            if alpha != loggedAlpha {
                loggedAlpha = alpha
                // Shows in Save Diagnostics: which windows were drawn see-through, and why.
                FileHandle.standardError.write(Data("[window] \(remoteId) see-through=\(alpha) argb=\(surface.hasAlpha) layered=\(info.isLayered) exStyle=0x\(String(info.extendedStyle, radix: 16))\n".utf8))
            }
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

    // GFX surfaces go straight to the GPU: two IOSurfaces take turns (one is shown while the other
    // is written), each tracking what changed since it was last written. Only changed rows are
    // copied, and Core Animation shows the surface without a CPU redraw, which keeps video smooth.
    private let surfaceLayer = CALayer()
    private var ioSurfaces: [IOSurface] = []
    private var ioDirty: [CGRect] = [.null, .null]
    private var ioIndex = 0
    private var ioCrop: CGRect = .null
    private var ioAlpha = false
    /// Remote windows are drawn with their alpha from the very first frame: in RemoteApp mode the
    /// surfaces carry real transparency (menu shadows, rounded corners), and switching to it
    /// after the first frame showed as a black flash. Only a window whose pixels stay fully
    /// transparent while it updates (alpha byte unused) is drawn opaque instead.
    private var blankAlphaFrames = 0
    private var alphaUnused = false
    private static let blankFramesBeforeOpaque = 12
    var showsAlpha: Bool { ioAlpha && !surfaceLayer.isHidden }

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
        surfaceLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
                                "hidden": NSNull(), "frame": NSNull()]
        surfaceLayer.contentsGravity = .resize
        surfaceLayer.magnificationFilter = .nearest
        surfaceLayer.anchorPoint = .zero
        surfaceLayer.isHidden = true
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
        surfaceLayer.isHidden = true
        ioCrop = .null
        // A different pixel source (desktop framebuffer vs GFX surface) invalidates everything
        // painted before; a partial redraw would leave the old source visible around the damage.
        redrawWholeView = true
        lastCrop = .null
        needsDisplay = true
        PerfStats.shared.recordShow(CACurrentMediaTime() - started)
    }

    /// Shows a GFX surface. `crop` is the visible part of the window in surface pixels. The
    /// content keeps its natural size, pinned to the top-left: while a resize is under way the
    /// old pixels stay sharp (never stretched) until the server sends the new size.
    func showSurface(_ store: FrameStore, crop: CGRect, forceAlpha: Bool) -> Bool {
        let started = CACurrentMediaTime()
        let crop = crop.integral
        guard crop.width >= 1, crop.height >= 1 else { return false }
        let dirty = store.takeDirty()
        if !alphaUnused && !forceAlpha && !dirty.isNull {
            if store.alphaIsBlank(in: crop) {
                blankAlphaFrames += 1
                if blankAlphaFrames >= Self.blankFramesBeforeOpaque { alphaUnused = true }
            } else {
                blankAlphaFrames = 0
            }
        }
        let alpha = forceAlpha || !alphaUnused

        if crop != ioCrop || ioSurfaces.isEmpty {
            guard let a = Self.makeSurface(crop.size), let b = Self.makeSurface(crop.size) else { return false }
            ioSurfaces = [a, b]
            ioDirty = [crop, crop]
            ioCrop = crop
        } else if alpha != ioAlpha {
            ioDirty = [crop, crop]
        } else if dirty.isNull && !surfaceLayer.isHidden {
            return alpha // nothing new
        }
        ioAlpha = alpha
        for i in 0..<2 where !dirty.isNull { ioDirty[i] = ioDirty[i].union(dirty) }

        let next = 1 - ioIndex
        let target = ioSurfaces[next]
        target.lock(options: [], seed: nil)
        store.blit(ioDirty[next], origin: crop.origin, to: target.baseAddress, destStride: target.bytesPerRow,
                   destWidth: target.width, destHeight: target.height, opaque: !alpha)
        target.unlock(options: [], seed: nil)
        ioDirty[next] = .null
        ioIndex = next

        let s = DisplayScale.value
        let size = NSSize(width: crop.width / s, height: crop.height / s)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if surfaceLayer.superlayer !== layer { layer?.addSublayer(surfaceLayer) }
        surfaceLayer.isHidden = false
        surfaceLayer.isOpaque = !alpha
        surfaceLayer.contentsScale = s
        // A session at standard resolution on a Retina screen is stretched: smooth it rather
        // than doubling pixels.
        surfaceLayer.magnificationFilter = s < (window?.backingScaleFactor ?? s) ? .linear : .nearest
        surfaceLayer.frame = CGRect(x: 0, y: bounds.height - size.height, width: size.width, height: size.height)
        surfaceLayer.contents = target
        CATransaction.commit()
        if frameImage != nil {
            frameImage = nil
            needsDisplay = true
        }
        PerfStats.shared.recordShow(CACurrentMediaTime() - started)
        PerfStats.shared.recordPresented()
        return alpha
    }

    private static func makeSurface(_ size: CGSize) -> IOSurface? {
        IOSurface(properties: [.width: Int(size.width), .height: Int(size.height), .bytesPerElement: 4,
                               .pixelFormat: 0x4247_5241 /* 'BGRA' */])
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // Keep the surface pinned to the top-left while the window changes size.
        if !surfaceLayer.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surfaceLayer.frame.origin = CGPoint(x: 0, y: newSize.height - surfaceLayer.frame.height)
            CATransaction.commit()
        }
        redrawWholeView = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Replace pixels instead of blending over them: the old frame is still underneath.
        ctx.clear(dirtyRect)
        guard let image = frameImage else { return } // a GFX surface layer shows the window instead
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
        // Windows: 120 units per notch, which scrolls 3 lines, about 100 points (at any display
        // scale, since apps scale lines with DPI). Trackpads report points (already accelerated
        // by macOS), wheels report lines.
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.2 : 40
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

/// How windows behave while the user drags one of their edges.
enum ResizeStyle: String, CaseIterable {
    /// Live, unless the server is slow to answer size changes.
    case automatic
    /// The remote window follows the drag.
    case live
    /// Only an outline follows the drag; the window changes once the mouse is released.
    case outline

    static let defaultsKey = "resizeStyle"
    /// Above this answer time, automatic mode uses an outline.
    static let slowLatency: CFTimeInterval = 0.25

    static var current: ResizeStyle {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(ResizeStyle.init(rawValue:)) ?? .automatic
    }

    var title: String {
        switch self {
        case .automatic: return L("Automatic")
        case .live: return L("Live")
        case .outline: return L("Outline Only")
        }
    }
}

/// The frame Windows Server draws while you resize with "show window contents" off.
final class ResizeOutlineWindow: NSWindow {
    init(frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .popUpMenu
        isReleasedWhenClosed = false
        let view = NSView()
        view.wantsLayer = true
        view.layer?.borderWidth = 3
        view.layer?.cornerRadius = 8
        view.layer?.borderColor = NSColor.controlAccentColor.cgColor
        view.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        contentView = view
    }
}
