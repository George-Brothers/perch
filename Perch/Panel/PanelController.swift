import AppKit
import SwiftUI

/// The dropdown that hangs from the bird. It's built on first use, kept for
/// reuse, and listens for outside clicks only while it's open.
@MainActor
final class PanelController {
    private let makeContent: () -> AnyView
    private var panel: PerchPanel?
    private var anchor: PanelAnchor?
    /// Once you start using the panel it holds still: as it resizes, its top
    /// and right edges stay put (the rows are right-aligned, like the bar), so
    /// nothing shifts under the pointer. Until then it follows the anchor while
    /// its content loads.
    private var pinned: (right: CGFloat, top: CGFloat)?
    private var pinLater: DispatchWorkItem?

    init(makeContent: @escaping () -> AnyView) {
        self.makeContent = makeContent
    }

    /// Where the panel's top-left corner goes, instead of hanging from the
    /// anchor (Arrange over the menu bar covers the bar from the left edge).
    var topLeft: (() -> NSPoint?)?

    /// Runs each time the panel opens.
    var onOpen: (() -> Void)?

    var isOpen: Bool { panel?.isVisible == true }

    func toggle(anchor: PanelAnchor?) {
        isOpen ? close() : open(anchor: anchor)
    }

    func open(anchor: PanelAnchor?) {
        self.anchor = anchor
        let panel = self.panel ?? makePanel()
        self.panel = panel
        pinned = nil
        position()
        pinLater?.cancel()
        let pin = DispatchWorkItem { [weak self] in self?.pin() }
        pinLater = pin
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: pin)
        panel.orderFrontRegardless()
        panel.makeKey()
        // After the panel is key, so a text field in it can take focus.
        onOpen?()
        MenuBarGeometry.ignoredWindowNumbers.insert(panel.windowNumber)
        panel.watchForClose { [weak self] in self?.close() }
    }

    /// Runs when the panel closes, however it was closed.
    var onClose: (() -> Void)?

    func close() {
        let wasOpen = isOpen
        pinLater?.cancel()
        pinned = nil
        panel?.orderOut(nil)
        panel?.stopWatching()
        if wasOpen { onClose?() }
    }

    private func makePanel() -> PerchPanel {
        // The panel grows downward as items load, so its top edge stays put.
        let panel = PerchPanel(makeContent()) { [weak self] in self?.position() }
        panel.onMouseDown = { [weak self] _ in
            self?.pin()
            return false
        }
        return panel
    }

    private func pin() {
        guard isOpen, pinned == nil, let frame = panel?.frame else { return }
        pinned = (frame.maxX, frame.maxY)
    }

    private func position() {
        guard let panel else { return }
        if let corner = topLeft?() { return panel.setTopLeft(x: corner.x, y: corner.y) }
        let width = panel.frame.width
        func inside(_ visible: NSRect, _ x: CGFloat) -> CGFloat {
            min(max(x, visible.minX + 8), visible.maxX - width - 8)
        }
        if let pinned, let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
            return panel.setTopLeft(x: inside(visible, pinned.right - width), y: pinned.top)
        }
        let anchorFrame = PanelAnchorScreen.frame(anchor)
        guard let visible = (anchorFrame.flatMap(PanelAnchorScreen.of) ?? NSScreen.main)?.visibleFrame else { return }
        panel.setTopLeft(x: inside(visible, (anchorFrame?.midX ?? visible.midX) - width / 2),
                         y: (anchorFrame?.minY ?? visible.maxY) - 6)
    }
}
