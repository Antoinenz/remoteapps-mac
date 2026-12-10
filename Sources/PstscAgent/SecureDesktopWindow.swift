import AppKit

/// Windows shows UAC prompts (and the lock screen) on a separate secure desktop that RemoteApp
/// can't turn into windows; its pixels only arrive in the shared desktop framebuffer. While
/// that desktop is up, this window shows the whole remote screen over the Mac's primary
/// display, where the remote desktop sits, so the prompt can be answered.
final class SecureDesktopWindow: NSWindow {
    private let session: RDPSession
    private let remoteView: RemoteContentView

    init(session: RDPSession) {
        self.session = session
        remoteView = RemoteContentView(session: session)
        let frame = DisplayScale.primaryFrame ?? NSScreen.screens.first?.frame ?? .zero
        super.init(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        level = .modalPanel
        backgroundColor = .black
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = remoteView
    }

    override var canBecomeKey: Bool { true }

    func present() {
        refresh()
        NSApp.activate()
        makeKeyAndOrderFront(nil)
        makeFirstResponder(remoteView)
    }

    func refresh() {
        let s = DisplayScale.value
        let size = CGSize(width: frame.width * s, height: frame.height * s)
        remoteView.show(session.frames.image(of: CGRect(origin: .zero, size: size)))
    }

    func dismiss() {
        KeyboardBridge.shared.releaseAll()
        orderOut(nil)
    }
}
