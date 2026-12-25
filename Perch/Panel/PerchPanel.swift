import AppKit
import SwiftUI

/// What Perch's bar and Arrange are drawn in: a borderless panel that floats
/// over everything, sizes itself to its content, and can still take key events
/// (for Escape).
final class PerchPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    /// Any click in the panel, before it's handled. True if this took care of it.
    var onMouseDown: ((NSEvent) -> Bool)?
    private var resizeObserver: NSObjectProtocol?
    private var monitors: [Any] = []

    /// `reposition` runs whenever the content changes the panel's size.
    init(_ content: some View, reposition: @escaping @MainActor () -> Void) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 380, height: 40),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let hosting = NSHostingController(rootView: content)
        hosting.sizingOptions = [.preferredContentSize]
        contentViewController = hosting
        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: self, queue: .main
        ) { _ in MainActor.assumeIsolated { reposition() } }
    }

    /// Puts the panel's top-left corner here, on whole points.
    func setTopLeft(x: CGFloat, y: CGFloat) {
        let origin = NSPoint(x: x.rounded(), y: (y - frame.height).rounded())
        if frame.origin != origin { setFrameOrigin(origin) }
    }

    /// Calls `close` on Escape and on clicks in other apps (other menu bar
    /// icons too), until `stopWatching`. Clicks on Perch's own item come to
    /// Perch directly, and ones on empty menu bar space toggle the panel (see
    /// `MenuBarController`). Perch's own moves post clicks as well.
    func watchForClose(_ close: @escaping @MainActor () -> Void) {
        stopWatching()
        let clicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            MainActor.assumeIsolated {
                if !IconMover.isOwn(event), !MenuBarGeometry.isEmptyMenuBarSpace(event.locationInWindow) { close() }
            }
        }
        let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return event } // Escape
            MainActor.assumeIsolated { close() }
            return nil
        }
        monitors = [clicks, keys].compactMap { $0 }
    }

    func stopWatching() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }

    /// Perch never becomes the active app, so the panel may not be key when you
    /// click it. Make it key first so the very first click reaches the control.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            if onMouseDown?(event) == true { return }
        }
        if event.type == .leftMouseDown, !isKeyWindow {
            makeKey()
        }
        super.sendEvent(event)
    }
}

/// What a panel hangs from: a frame in screen coordinates (bottom-left origin),
/// read again each time the panel repositions, since items move.
typealias PanelAnchor = @MainActor () -> NSRect?

enum PanelAnchorScreen {
    /// The display an anchor sits on.
    static func of(_ frame: NSRect) -> NSScreen? {
        NSScreen.screens.first { NSMouseInRect(NSPoint(x: frame.midX, y: frame.midY), $0.frame, false) }
    }

    /// The anchor's frame, if it's in the menu bar. While Control Center
    /// restarts, Perch's items can briefly report one that isn't; panels hang
    /// from the top of the screen then.
    @MainActor static func frame(_ anchor: PanelAnchor?) -> NSRect? {
        anchor?().flatMap { MenuBarGeometry.isInMenuBar(NSPoint(x: $0.midX, y: $0.midY)) ? $0 : nil }
    }
}
