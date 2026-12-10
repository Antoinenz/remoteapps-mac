import AppKit
import QuartzCore
import PstscRDP

/// One RemoteApp window as reported by the server. Coordinates are remote desktop pixels
/// (top-left origin), which map 1:1 to points on the primary Mac screen.
struct RemoteWindowInfo {
    let id: UInt32
    let ownerId: UInt32
    let style: UInt32
    let extendedStyle: UInt32
    let showState: UInt32
    let title: String
    /// Visible part of the window (invisible Windows resize borders removed).
    let frame: CGRect
    /// Top-left of the whole window, including the invisible borders. GFX surfaces start here.
    let origin: CGPoint
    /// Size of the whole window, including the invisible borders.
    let windowSize: CGSize

    /// The visible part in the window's own coordinates, i.e. where to crop its GFX surface.
    var surfaceCrop: CGRect { frame.offsetBy(dx: -origin.x, dy: -origin.y) }

    static let showHidden: UInt32 = 0
    static let showMinimized: UInt32 = 2
    static let showMaximized: UInt32 = 3

    private static let wsPopup: UInt32 = 0x8000_0000
    private static let wsCaption: UInt32 = 0x00C0_0000
    /// WS_SYSMENU | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX: only real app windows have these.
    private static let wsAppFrame: UInt32 = 0x0008_0000 | 0x0004_0000 | 0x0002_0000 | 0x0001_0000
    private static let wsExToolWindow: UInt32 = 0x0000_0080
    private static let wsExAppWindow: UInt32 = 0x0004_0000
    private static let wsExLayered: UInt32 = 0x0008_0000

    /// Layered windows (menu drop shadows, fading popups) have per-pixel alpha; drawn opaque they
    /// turn into black boxes over the window below.
    var isLayered: Bool { extendedStyle & Self.wsExLayered != 0 }

    /// Menus, tooltips and similar: must never take focus or the remote closes them.
    /// Apps that draw their own title bar (KakaoTalk, Steam) are WS_POPUP too, but keep
    /// system-menu/resize/minimize styles or WS_EX_APPWINDOW, so those count as app windows.
    var isPopup: Bool {
        if extendedStyle & Self.wsExAppWindow != 0 { return false }
        if extendedStyle & Self.wsExToolWindow != 0 { return true }
        return style & Self.wsPopup != 0 && style & Self.wsCaption == 0 && style & Self.wsAppFrame == 0
    }
}

protocol RDPSessionDelegate: AnyObject {
    func sessionDidConnect(_ session: RDPSession)
    /// RemoteApp mode: programs can be launched from now on.
    func sessionDidBecomeReady(_ session: RDPSession)
    /// Another user is signed in on the remote PC (Windows Pro allows only one); the remote screen
    /// is asking them whether to let us in, and logon fails if nobody answers.
    func sessionFoundOtherUserSignedIn(_ session: RDPSession)
    func session(_ session: RDPSession, didDisconnect reason: RDPSession.DropReason, message: String?)
    /// A remote tray icon showed a balloon tip (shown as a Mac notification).
    func session(_ session: RDPSession, trayBalloonFrom windowId: UInt32, iconId: UInt32, title: String, text: String)
    func session(_ session: RDPSession, windowChanged info: RemoteWindowInfo)
    func session(_ session: RDPSession, windowRemoved id: UInt32)
    /// rect: changed part of the shared desktop framebuffer (legacy drawing, may be .null).
    /// windowIds: windows whose own GFX surface changed.
    func session(_ session: RDPSession, framesChangedIn rect: CGRect, windowIds: Set<UInt32>)
    func session(_ session: RDPSession, failedToLaunch program: String, code: UInt16)
    func session(_ session: RDPSession, windowId: UInt32, icon: CGImage)
    /// The user grabbed a window's title bar or border on the remote side: move/size it locally.
    func session(_ session: RDPSession, localMoveSizeStartedFor windowId: UInt32, type: UInt16)
    /// Which program owns a window (answer to requestAppId).
    func session(_ session: RDPSession, windowId: UInt32, imageName: String, applicationId: String)
    /// Text was copied on the remote PC; put it on the Mac clipboard.
    func session(_ session: RDPSession, clipboardText text: String)
}

/// Remote pixels per Mac point: 2 on a Retina display. Remote coordinates are pixels everywhere;
/// Mac windows and mouse events are points, so mapping goes through this value.
enum DisplayScale {
    static var value: CGFloat = 1
    /// The Mac's primary screen frame when the session was set up. Remote coordinates were
    /// negotiated against it, so mapping keeps using it until the next connection, even if the
    /// displays change meanwhile (resolution change, monitor plugged in).
    static var primaryFrame: CGRect?

    /// The Mac's displays as the session sees them. Compared after a display change to tell
    /// whether the session needs the new layout.
    struct Layout: Equatable {
        var frames: [CGRect] = []
        var scale: CGFloat = 1
    }

    static func currentLayout() -> Layout {
        Layout(frames: NSScreen.screens.map(\.frame), scale: NSScreen.screens.first?.backingScaleFactor ?? 1)
    }
}

/// The cursor shape the remote side last asked for, shown while the pointer is over remote windows.
final class RemoteCursorStore {
    static let shared = RemoteCursorStore()
    private(set) var cursor: NSCursor = .arrow

    private init() {}

    func update(_ cursor: NSCursor) {
        self.cursor = cursor
        NotificationCenter.default.post(name: .remoteCursorChanged, object: nil)
    }
}

extension Notification.Name {
    static let remoteCursorChanged = Notification.Name("PstscRemoteCursorChanged")
}

/// Mirror of the remote framebuffer. Written on the RDP thread, read on the main thread.
final class FrameStore: @unchecked Sendable {
    private let lock = NSLock()
    private var pixels: UnsafeMutableRawPointer?
    private var width = 0
    private var height = 0
    /// Pixels changed since the last takeDirty(), in this store's own coordinates.
    private var dirtySinceRead: CGRect = .null
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var alphaFlag = false
    /// The pixels carry real alpha (a GFX surface the server created as ARGB).
    var hasAlpha: Bool {
        get { lock.lock(); defer { lock.unlock() }; return alphaFlag }
        set { lock.lock(); alphaFlag = newValue; lock.unlock() }
    }

    deinit { pixels?.deallocate() }

    func copy(from buffer: UnsafePointer<UInt8>, stride: Int, desktopWidth: Int, desktopHeight: Int, dirty: CGRect) {
        lock.lock()
        defer { lock.unlock() }

        if desktopWidth != width || desktopHeight != height {
            pixels?.deallocate()
            width = desktopWidth
            height = desktopHeight
            pixels = UnsafeMutableRawPointer.allocate(byteCount: width * height * 4, alignment: 16)
            let whole = CGRect(x: 0, y: 0, width: width, height: height)
            _ = copyRows(from: buffer, stride: stride, rect: whole)
            dirtySinceRead = whole
        } else if let r = copyRows(from: buffer, stride: stride, rect: dirty) {
            dirtySinceRead = dirtySinceRead.union(r)
        }
    }

    /// Hands out the area changed since the last call, so only that part is rebuilt and uploaded.
    func takeDirty() -> CGRect {
        lock.lock()
        defer { lock.unlock() }
        let dirty = dirtySinceRead
        dirtySinceRead = .null
        return dirty
    }

    @discardableResult
    private func copyRows(from buffer: UnsafePointer<UInt8>, stride: Int, rect: CGRect) -> CGRect? {
        guard let pixels else { return nil }
        let r = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !r.isEmpty else { return nil }
        let rowBytes = Int(r.width) * 4
        for row in Int(r.minY)..<Int(r.maxY) {
            let src = buffer + row * stride + Int(r.minX) * 4
            let dst = pixels + row * width * 4 + Int(r.minX) * 4
            dst.copyMemory(from: src, byteCount: rowBytes)
        }
        return r
    }

    var pixelSize: (width: Int, height: Int) {
        lock.lock(); defer { lock.unlock() }
        return (width, height)
    }

    /// Copies `rect` (store coordinates) into `dest`, a buffer whose top-left is `origin` in store
    /// coordinates. opaque: force the alpha byte to 0xFF (the 4th byte of XRGB surfaces is not alpha).
    func blit(_ rect: CGRect, origin: CGPoint, to dest: UnsafeMutableRawPointer, destStride: Int,
              destWidth: Int, destHeight: Int, opaque: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let pixels else { return }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            .intersection(CGRect(x: origin.x, y: origin.y, width: CGFloat(destWidth), height: CGFloat(destHeight)))
        let r = rect.integral.intersection(bounds)
        guard !r.isEmpty else { return }
        let count = Int(r.width)
        for row in Int(r.minY)..<Int(r.maxY) {
            let src = pixels + row * width * 4 + Int(r.minX) * 4
            let dst = dest + (row - Int(origin.y)) * destStride + (Int(r.minX) - Int(origin.x)) * 4
            if opaque {
                let s = src.assumingMemoryBound(to: UInt32.self)
                let d = dst.assumingMemoryBound(to: UInt32.self)
                for i in 0..<count { d[i] = s[i] | 0xFF00_0000 }
            } else {
                dst.copyMemory(from: src, byteCount: count * 4)
            }
        }
    }

    /// Whether every sampled pixel in `rect` has alpha 0, i.e. the 4th byte carries no alpha at
    /// all. Samples the outer edge and a sparse grid, a few hundred pixels at most.
    func alphaIsBlank(in rect: CGRect) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let pixels else { return false }
        let r = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard r.width >= 4, r.height >= 4 else { return false }
        var nonZero = 0
        func sample(_ x: Int, _ y: Int) {
            if pixels.load(fromByteOffset: (y * width + x) * 4 + 3, as: UInt8.self) != 0 { nonZero += 1 }
        }
        let x0 = Int(r.minX), y0 = Int(r.minY), x1 = Int(r.maxX) - 1, y1 = Int(r.maxY) - 1
        let steps = 24
        for i in 0...steps {
            let x = x0 + (x1 - x0) * i / steps, y = y0 + (y1 - y0) * i / steps
            sample(x, y0); sample(x, y1); sample(x0, y); sample(x1, y)
            sample(x, y0 + 2); sample(x, y1 - 2); sample(x0 + 2, y); sample(x1 - 2, y)
            for j in stride(from: 1, to: steps, by: 4) { sample(x, y0 + (y1 - y0) * j / steps) }
        }
        return nonZero == 0
    }

    /// Copies the given desktop rectangle into a standalone image. alpha: the pixels carry per-pixel
    /// alpha (GFX ARGB surfaces of layered windows such as menu shadows); otherwise the 4th byte is unused.
    func image(of rect: CGRect, alpha: Bool = false) -> CGImage? {
        let started = CACurrentMediaTime()
        defer { PerfStats.shared.recordImage(CACurrentMediaTime() - started) }
        lock.lock()
        defer { lock.unlock() }

        guard let pixels else { return nil }
        let r = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !r.isEmpty else { return nil }

        let w = Int(r.width), h = Int(r.height)
        let rowBytes = w * 4
        let byteCount = rowBytes * h
        // malloc (not Data(count:)): no zero-fill of the whole crop, and CGImage owns the buffer.
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        for row in 0..<h {
            let src = pixels + (Int(r.minY) + row) * width * 4 + Int(r.minX) * 4
            (buffer + row * rowBytes).copyMemory(from: src, byteCount: rowBytes)
        }
        guard let provider = CGDataProvider(dataInfo: buffer, data: UnsafeRawPointer(buffer), size: byteCount,
                                            releaseData: { info, _, _ in info?.deallocate() }) else {
            buffer.deallocate()
            return nil
        }
        // FreeRDP BGRX32/BGRA32 == little-endian XRGB/ARGB
        let alphaInfo: CGImageAlphaInfo = alpha ? .premultipliedFirst : .noneSkipFirst
        let info = CGBitmapInfo(rawValue: alphaInfo.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: colorSpace, bitmapInfo: info, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Swift face of the C client. Delegate calls are always delivered on the main thread.
final class RDPSession {
    weak var delegate: RDPSessionDelegate?
    let frames = FrameStore()

    private var client: OpaquePointer?
    private let dirtyLock = NSLock()
    private var pendingDirty: CGRect = .null
    private var pendingWindows = Set<UInt32>()
    private var flushScheduled = false
    private let surfacesLock = NSLock()
    private var surfaces: [UInt32: FrameStore] = [:]
    /// Windows removed meanwhile: late surface updates for them must not recreate (and leak) a store.
    private var removedSurfaces = Set<UInt32>()

    /// Pixels of one window when the server uses the graphics pipeline (one surface per window).
    func surface(for windowId: UInt32) -> FrameStore? {
        surfacesLock.lock()
        defer { surfacesLock.unlock() }
        return surfaces[windowId]
    }

    func removeSurface(for windowId: UInt32) {
        surfacesLock.lock()
        surfaces[windowId] = nil
        removedSurfaces.insert(windowId)
        surfacesLock.unlock()
    }

    /// A window with this id exists again: allow its surface to be recreated.
    func reviveSurface(for windowId: UInt32) {
        surfacesLock.lock()
        removedSurfaces.remove(windowId)
        surfacesLock.unlock()
    }

    private func surfaceStore(for windowId: UInt32) -> FrameStore? {
        surfacesLock.lock()
        defer { surfacesLock.unlock() }
        if removedSurfaces.contains(windowId) { return nil }
        if let store = surfaces[windowId] { return store }
        let store = FrameStore()
        surfaces[windowId] = store
        return store
    }

    struct Options {
        var host: String
        var username: String
        var password: String
        /// true: each remote window is its own Mac window; false: the whole remote desktop in one window.
        var remoteApp = true
        var program = ""
        var programArguments = ""
        /// Shown to the remote PC as \\tsclient\pstsc
        var sharedFolder = ""
        /// A Mac folder shown as a drive in the remote Explorer, for exchanging files.
        var userDriveName = ""
        var userDrivePath = ""
        var desktopSize: CGSize
        var workArea: CGRect
        /// Remote pixels per Mac point (2 on Retina); everything in Options is already in pixels.
        var displayScale: UInt32 = 1
        /// Displays in Windows screen coordinates (primary first, at 0,0). More than one
        /// makes the remote desktop span all of them.
        var monitors: [CGRect] = []
        /// Offer H.264 so video arrives as a stream (Settings → Smooth video).
        var smoothVideo = UserDefaults.standard.bool(forKey: SettingsWindowController.Key.smoothVideo)
    }

    /// Top-left of the remote virtual desktop in Windows screen coordinates. Window positions are
    /// relative to the primary display, but mouse input is relative to this corner, which is
    /// negative when a display sits left of or above the primary one.
    private var inputOrigin: CGPoint = .zero

    /// False while Windows shows a desktop RemoteApp can't follow (UAC's secure desktop).
    private(set) var desktopMonitored = true
    var onDesktopMonitoredChanged: ((Bool) -> Void)?

    deinit { disconnect() }

    func connect(_ options: Options) -> Bool {
        disconnect()
        PerfStats.shared.start()
        PerfStats.shared.connectionStats = { [weak self] in
            guard let client = self?.client else { return nil }
            var stats = PstscStats()
            pstsc_client_take_stats(client, &stats)
            return stats
        }

        var callbacks = PstscCallbacks()
        callbacks.user = Unmanaged.passUnretained(self).toOpaque()
        callbacks.stateChanged = { user, state, errorCode, message in
            let session = RDPSession.from(user)
            let text = message.map { String(cString: $0) } ?? ""
            DispatchQueue.main.async { session.handleState(state, errorCode: errorCode, message: text) }
        }
        callbacks.windowChanged = { user, info in
            guard let info else { return }
            let session = RDPSession.from(user)
            let window = RDPSession.makeWindowInfo(info.pointee)
            session.reviveSurface(for: window.id)
            DispatchQueue.main.async { session.delegate?.session(session, windowChanged: window) }
        }
        callbacks.windowRemoved = { user, id in
            let session = RDPSession.from(user)
            DispatchQueue.main.async { session.delegate?.session(session, windowRemoved: id) }
        }
        callbacks.frameUpdated = { user, buffer, stride, desktopWidth, desktopHeight, x, y, width, height in
            guard let buffer else { return }
            let session = RDPSession.from(user)
            let dirty = CGRect(x: Int(x), y: Int(y), width: Int(width), height: Int(height))
            PerfStats.shared.recordFrame(bytes: Int(width) * Int(height) * 4)
            session.frames.copy(from: buffer, stride: Int(stride), desktopWidth: Int(desktopWidth),
                                desktopHeight: Int(desktopHeight), dirty: dirty)
            session.scheduleFlush(dirty: dirty)
        }
        callbacks.windowIcon = { user, windowId, width, height, pixels in
            guard let pixels, let image = RDPSession.makeIcon(pixels, width: Int(width), height: Int(height)) else { return }
            let session = RDPSession.from(user)
            DispatchQueue.main.async { session.delegate?.session(session, windowId: windowId, icon: image) }
        }
        callbacks.trayBalloon = { user, windowId, iconId, title, text in
            let session = RDPSession.from(user)
            let title = title.map { String(cString: $0) } ?? ""
            let text = text.map { String(cString: $0) } ?? ""
            DispatchQueue.main.async {
                session.delegate?.session(session, trayBalloonFrom: windowId, iconId: iconId, title: title, text: text)
            }
        }
        callbacks.localMoveSize = { user, windowId, start, type in
            guard start else { return }
            let session = RDPSession.from(user)
            DispatchQueue.main.async {
                session.delegate?.session(session, localMoveSizeStartedFor: windowId, type: type)
            }
        }
        callbacks.windowAppId = { user, windowId, _, imageName, applicationId in
            let session = RDPSession.from(user)
            let image = imageName.map { String(cString: $0) } ?? ""
            let appId = applicationId.map { String(cString: $0) } ?? ""
            DispatchQueue.main.async {
                session.delegate?.session(session, windowId: windowId, imageName: image, applicationId: appId)
            }
        }
        callbacks.windowSurfaceUpdated = { user, windowId, buffer, stride, surfaceWidth, surfaceHeight, x, y, width, height, hasAlpha in
            guard let buffer else { return }
            let session = RDPSession.from(user)
            let dirty = CGRect(x: Int(x), y: Int(y), width: Int(width), height: Int(height))
            PerfStats.shared.recordFrame(bytes: Int(width) * Int(height) * 4)
            guard let store = session.surfaceStore(for: windowId) else { return }
            store.hasAlpha = hasAlpha
            store.copy(from: buffer, stride: Int(stride), desktopWidth: Int(surfaceWidth),
                       desktopHeight: Int(surfaceHeight), dirty: dirty)
            session.scheduleFlush(windowId: windowId)
        }
        callbacks.execResult = { user, result, _, program in
            guard result != 0 else { return }
            let session = RDPSession.from(user)
            let name = program.map { String(cString: $0) } ?? ""
            DispatchQueue.main.async { session.delegate?.session(session, failedToLaunch: name, code: result) }
        }
        callbacks.cursorUpdated = { _, width, height, hotX, hotY, pixels in
            var cursor = NSCursor.arrow
            if let pixels, width > 0, height > 0,
               let image = RDPSession.makeCursorImage(pixels, width: Int(width), height: Int(height)) {
                // The session runs at the Mac's backing scale (200% on Retina), so Windows sends
                // cursors in pixels at that scale. NSCursor wants points: size and hotspot both
                // divide by the scale, or the cursor shows twice as big with its click point off.
                // NSCursor hotspots are measured from the top-left, like Windows.
                let scale = max(DisplayScale.value, 1)
                let nsImage = NSImage(cgImage: image, size: NSSize(width: CGFloat(width) / scale,
                                                                   height: CGFloat(height) / scale))
                cursor = NSCursor(image: nsImage,
                                  hotSpot: NSPoint(x: CGFloat(hotX) / scale, y: CGFloat(hotY) / scale))
            }
            DispatchQueue.main.async { RemoteCursorStore.shared.update(cursor) }
        }
        callbacks.desktopMonitored = { user, monitored in
            let session = RDPSession.from(user)
            DispatchQueue.main.async {
                guard session.desktopMonitored != monitored else { return }
                session.desktopMonitored = monitored
                session.onDesktopMonitoredChanged?(monitored)
            }
        }
        callbacks.clipboardText = { user, text, length in
            guard let text, length > 0 else { return }
            let units = UnsafeBufferPointer(start: text, count: Int(length))
            let string = String(decoding: units, as: UTF16.self)
            guard !string.isEmpty else { return }
            let session = RDPSession.from(user)
            DispatchQueue.main.async { session.delegate?.session(session, clipboardText: string) }
        }

        guard let client = pstsc_client_new(callbacks) else { return false }
        self.client = client

        // strdup'd copies stay valid for the whole start call; the C side copies what it keeps.
        let strings = [options.host, options.username, options.password, options.program,
                       options.programArguments, options.sharedFolder,
                       options.userDriveName, options.userDrivePath].map { $0.withCString { strdup($0) } }
        defer {
            if let password = strings[2] { memset(password, 0, strlen(password)) }
            strings.forEach { free($0) }
        }
        var opts = PstscConnectOptions()
        opts.host = UnsafePointer(strings[0])
        opts.username = UnsafePointer(strings[1])
        opts.password = UnsafePointer(strings[2])
        opts.remoteApp = options.remoteApp
        opts.program = UnsafePointer(strings[3])
        opts.programArguments = UnsafePointer(strings[4])
        opts.sharedFolder = UnsafePointer(strings[5])
        opts.userDriveName = UnsafePointer(strings[6])
        opts.userDrivePath = UnsafePointer(strings[7])
        opts.desktopWidth = UInt32(options.desktopSize.width)
        opts.desktopHeight = UInt32(options.desktopSize.height)
        opts.displayScale = options.displayScale
        opts.smoothVideo = options.smoothVideo
        opts.workAreaX = Int32(options.workArea.minX)
        opts.workAreaY = Int32(options.workArea.minY)
        opts.workAreaWidth = UInt32(options.workArea.width)
        opts.workAreaHeight = UInt32(options.workArea.height)
        let monitors = options.monitors.enumerated().map { index, rect in
            PstscMonitor(x: Int32(rect.minX), y: Int32(rect.minY), width: UInt32(rect.width),
                         height: UInt32(rect.height), primary: index == 0)
        }
        inputOrigin = options.monitors.count > 1
            ? CGPoint(x: options.monitors.map(\.minX).min()!, y: options.monitors.map(\.minY).min()!)
            : .zero
        FileHandle.standardError.write(Data("[pstsc] desktop \(Int(options.desktopSize.width))x\(Int(options.desktopSize.height)) at \(options.displayScale)x, displays: \(options.monitors.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" }.joined(separator: "; "))\n".utf8))
        let started = monitors.withUnsafeBufferPointer { buffer -> Bool in
            opts.monitors = buffer.baseAddress
            opts.monitorCount = UInt32(buffer.count)
            return pstsc_client_start(client, &opts)
        }
        if !started {
            pstsc_client_free(client)
            self.client = nil
        }
        return started
    }

    func disconnect() {
        guard let client else { return }
        self.client = nil
        // Joins the RDP thread; it only ever posts to main asynchronously, so this cannot deadlock.
        pstsc_client_free(client)
        surfacesLock.lock()
        surfaces.removeAll()
        removedSurfaces.removeAll()
        surfacesLock.unlock()
    }

    // MARK: Input (desktop coordinates)

    func mouseMove(to p: CGPoint) {
        PerfStats.shared.recordInput()
        let q = inputPoint(p)
        pstsc_mouse_move(client, q.x, q.y)
    }

    func mouseButton(_ button: PstscMouseButton, down: Bool, at p: CGPoint) {
        PerfStats.shared.recordInput()
        let q = inputPoint(p)
        pstsc_mouse_button(client, button, down, q.x, q.y)
    }

    func mouseWheel(horizontal: Bool, delta: Int, at p: CGPoint) {
        PerfStats.shared.recordInput()
        let q = inputPoint(p)
        pstsc_mouse_wheel(client, horizontal, Int32(delta), q.x, q.y)
    }

    private func inputPoint(_ p: CGPoint) -> (x: Int32, y: Int32) {
        (Int32(p.x - inputOrigin.x), Int32(p.y - inputOrigin.y))
    }

    func key(_ macKeyCode: UInt16, down: Bool) {
        PerfStats.shared.recordInput()
        pstsc_key(client, macKeyCode, down)
    }

    /// One UTF-16 code unit typed through the Mac input method (Chinese, Japanese, Korean).
    func unicodeKey(_ codeUnit: UInt16, down: Bool) {
        PerfStats.shared.recordInput()
        pstsc_unicode_key(client, codeUnit, down)
    }

    func hangulKey(down: Bool) { pstsc_hangul_key(client, down) }

    func pressWindowsKey() { pstsc_windows_key(client) }

    // MARK: RemoteApp control

    func activate(windowId: UInt32) { pstsc_activate_window(client, windowId, true) }

    func command(windowId: UInt32, _ command: UInt16) { pstsc_window_command(client, windowId, command) }

    /// Arguments of the last launch per program, so a launch the server refused as "not ready yet"
    /// can be sent again (the server only reports the program, not its arguments).
    private(set) var lastArguments: [String: String] = [:]

    func launch(program: String, arguments: String = "") {
        lastArguments[program.lowercased()] = arguments
        program.withCString { program in
            arguments.withCString { args in
                pstsc_exec(client, program, arguments.isEmpty ? nil : args)
            }
        }
    }

    /// Launches a Start menu entry by its AppUserModelID (works for desktop and Store apps).
    func launch(appID: String) {
        launch(program: #"C:\Windows\explorer.exe"#, arguments: #"shell:AppsFolder\"# + appID)
    }

    static let commandMinimize: UInt16 = 0xF020
    static let commandMaximize: UInt16 = 0xF030
    static let commandClose: UInt16 = 0xF060
    static let commandRestore: UInt16 = 0xF120

    // MARK: Private

    func requestAppId(windowId: UInt32) { pstsc_request_app_id(client, windowId) }

    /// Tells the program behind a tray icon that the user clicked its balloon (NIN_BALLOONUSERCLICK).
    /// Announces local clipboard text to the remote PC (answered on its next paste).
    func setClipboardText(_ text: String) {
        guard let client else { return }
        var units = Array(text.utf16)
        units.append(0)
        units.withUnsafeBufferPointer { buffer in
            pstsc_set_clipboard_text(client, buffer.baseAddress, UInt32(buffer.count))
        }
    }

    func clickTrayBalloon(windowId: UInt32, iconId: UInt32) {
        pstsc_notify_event(client, windowId, iconId, 0x0405)
    }

    /// rect: the whole window (invisible borders included) in desktop coordinates.
    func moveWindow(_ windowId: UInt32, to rect: CGRect) {
        pstsc_window_move(client, windowId, Int32(rect.minX), Int32(rect.minY), Int32(rect.maxX), Int32(rect.maxY))
    }

    /// RGBA with straight alpha, top-down (remote cursor bitmap).
    private static func makeCursorImage(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int) -> CGImage? {
        let data = Data(bytes: pixels, count: width * height * 4)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue
                                | CGBitmapInfo.byteOrder32Big.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }

    /// BGRA with straight alpha, top-down.
    private static func makeIcon(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int) -> CGImage? {
        let data = Data(bytes: pixels, count: width * height * 4)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.first.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info, provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func from(_ user: UnsafeMutableRawPointer?) -> RDPSession {
        Unmanaged<RDPSession>.fromOpaque(user!).takeUnretainedValue()
    }

    private static func makeWindowInfo(_ c: PstscWindowInfo) -> RemoteWindowInfo {
        var frame = CGRect(x: Int(c.x), y: Int(c.y), width: Int(c.width), height: Int(c.height))
        if c.visibleWidth > 0 && c.visibleHeight > 0 {
            frame = CGRect(x: Int(c.x + c.visibleX), y: Int(c.y + c.visibleY),
                           width: Int(c.visibleWidth), height: Int(c.visibleHeight))
        }
        return RemoteWindowInfo(id: c.windowId, ownerId: c.ownerWindowId, style: c.style,
                                extendedStyle: c.extendedStyle, showState: c.showState,
                                title: String(cString: c.title), frame: frame,
                                origin: CGPoint(x: Int(c.x), y: Int(c.y)),
                                windowSize: CGSize(width: Int(c.width), height: Int(c.height)))
    }

    /// Why a connection ended, which decides whether to reconnect on our own.
    enum DropReason {
        /// Network trouble or the PC went away: worth reconnecting.
        case network
        /// Wrong password or account problem: ask the user.
        case credentials
        /// The remote session was signed out or timed out; a fresh one can be started right away.
        case loggedOff
        /// The remote side ended it on purpose (another device took the session, server shutdown, …).
        case remoteEnded
        /// We stopped it ourselves.
        case cancelled

        init(errorCode: UInt32) {
            let errorClass = (errorCode >> 16) & 0xFFFF
            let type = errorCode & 0xFFFF
            switch errorClass {
            case 1: // ERRINFO: the server said why it disconnected us
                // RPC_INITIATED_LOGOFF, IDLE_TIMEOUT, LOGON_TIMEOUT, LOGOFF_BY_USER
                self = [0x02, 0x03, 0x04, 0x0C].contains(type) ? .loggedOff : .remoteEnded
            case 2: // ERRCONNECT
                let credentialErrors: Set<UInt32> = [0x09, 0x0E, 0x0F, 0x12, 0x13, 0x14, 0x15, 0x17, 0x18, 0x19]
                if type == 0x0B {
                    self = .cancelled
                } else if credentialErrors.contains(type) {
                    self = .credentials
                } else {
                    self = .network
                }
            default:
                self = .network
            }
        }
    }

    private func handleState(_ state: PstscState, errorCode: UInt32, message: String) {
        switch state {
        case PSTSC_STATE_CONNECTED:
            delegate?.sessionDidConnect(self)
        case PSTSC_STATE_READY:
            delegate?.sessionDidBecomeReady(self)
        case PSTSC_STATE_OTHER_USER_SIGNED_IN:
            delegate?.sessionFoundOtherUserSignedIn(self)
        case PSTSC_STATE_FAILED, PSTSC_STATE_DISCONNECTED:
            delegate?.session(self, didDisconnect: DropReason(errorCode: errorCode), message: message.isEmpty ? nil : message)
        default:
            break
        }
    }

    /// Coalesces paint notifications so the main thread refreshes at most once per run loop pass.
    private func scheduleFlush(dirty: CGRect = .null, windowId: UInt32? = nil) {
        dirtyLock.lock()
        pendingDirty = pendingDirty.union(dirty)
        if let windowId { pendingWindows.insert(windowId) }
        let alreadyScheduled = flushScheduled
        flushScheduled = true
        dirtyLock.unlock()
        guard !alreadyScheduled else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dirtyLock.lock()
            let rect = self.pendingDirty
            let windows = self.pendingWindows
            self.pendingDirty = .null
            self.pendingWindows.removeAll()
            self.flushScheduled = false
            self.dirtyLock.unlock()
            self.delegate?.session(self, framesChangedIn: rect, windowIds: windows)
        }
    }
}
