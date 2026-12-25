import AppKit
import SwiftUI

/// Perch's bar: every icon that's hidden or doesn't fit, in a small bar under
/// the menu bar. Nothing in the menu bar moves. Clicking an icon opens its
/// menu right there (see `MenuMirror`).
@MainActor
final class DrawerController {
    private let engine: LayoutEngine
    private let images: IconImages
    private var panel: PerchPanel?
    private var anchor: PanelAnchor?
    /// Bumped whenever the bar opens or closes or you press an icon, so an earlier press can tell it's stale.
    private(set) var generation = 0

    /// Opens the icon's own menu with its top-left corner at the point, and
    /// returns once it's done: true if Perch's bar should close too (you picked
    /// something), false to leave it open. Set by the app.
    var onOpenItem: ((MenuBarItem, NSPoint) async -> Bool)?
    /// Which icon's menu is open, so it stays highlighted like in the menu bar.
    private let state = DrawerState()
    var onOpenArrange: (() -> Void)?

    init(engine: LayoutEngine, images: IconImages) {
        self.engine = engine
        self.images = images
    }

    var isOpen: Bool { panel?.isVisible == true }

    /// Builds the bar ahead of the first click.
    func prepare() {
        guard panel == nil else { return }
        panel = makePanel()
        panel?.displayIfNeeded()
    }

    func toggle(anchor: PanelAnchor?) {
        isOpen ? close() : open(anchor: anchor)
    }

    func open(anchor: PanelAnchor?) {
        self.anchor = anchor
        let panel = self.panel ?? makePanel()
        self.panel = panel
        generation += 1
        position()
        // No fade: it's there the moment you click, like a menu.
        panel.orderFrontRegardless()
        panel.makeKey() // for Escape
        MenuBarGeometry.ignoredWindowNumbers.insert(panel.windowNumber)
        panel.watchForClose { [weak self] in self?.close() }

        // Hidden icons are off screen, so the pictures come from the last time
        // they were showing. Just refresh which icons are hidden.
        engine.refresh()
    }

    func close() {
        guard isOpen, let panel else { return }
        generation += 1
        state.activeKey = nil
        panel.orderOut(nil)
        panel.stopWatching()
    }

    private func makePanel() -> PerchPanel {
        let view = DrawerView(
            engine: engine,
            images: images,
            state: state,
            onOpen: { [weak self] in self?.openItem($0) },
            onPoint: { [weak self] in self?.readAhead() },
            onArrange: { [weak self] in
                self?.close()
                self?.onOpenArrange?()
            },
            onClose: { [weak self] in self?.close() }
        )
        // Its right edge stays under the bird as it grows or shrinks.
        let panel = PerchPanel(view) { [weak self] in self?.position() }
        // Menus open when you press, not when you let go.
        panel.onMouseDown = { [weak self, weak panel] event in
            guard let self, let panel, event.type == .leftMouseDown, !event.modifierFlags.contains(.control),
                  let item = self.icon(at: panel.convertPoint(toScreen: event.locationInWindow)), MenuMirror.isReady(item) else { return false }
            self.openItem(item)
            return true
        }
        return panel
    }

    private func openItem(_ item: MenuBarItem) {
        guard let panel, isOpen, state.activeKey != item.key else { return }
        generation += 1 // instead of one that's still opening
        // The menu drops from the clicked icon, just under Perch's bar,
        // which stays open like the menu bar does.
        let point = NSPoint(x: panel.frame.minX + (state.frames[item.key]?.minX ?? 0), y: panel.frame.minY - 2)
        let opening = generation
        state.activeKey = item.key
        // As in the menu bar: with one menu open, pointing at another icon opens that one's.
        // A timer, since an open menu keeps the pointer's events to itself.
        var next: MenuBarItem?
        let glide = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, next == nil, let other = self.icon(at: NSEvent.mouseLocation), other.key != item.key else { return }
                MenuMirror.readAhead(other)
                guard MenuMirror.isRead(other), MenuMirror.dismiss() else { return }
                next = other
            }
        }
        RunLoop.main.add(glide, forMode: .eventTracking)
        Task {
            let shouldClose = await onOpenItem?(item, point) ?? true
            glide.invalidate()
            // Perch's bar closed meanwhile, and may be open again for something else.
            guard generation == opening else { return }
            state.activeKey = nil
            if shouldClose { return close() }
            // Pressing another icon closes this menu and opens that icon. (Its menu had no
            // reading ahead, or it would be open. By now you may have let go.)
            if next == nil, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown) < 0.5, let other = icon(at: NSEvent.mouseLocation), other.key != item.key { next = other }
            if let next { openItem(next) } else { readAhead() }
        }
    }

    /// The icon at a point on screen.
    private func icon(at point: NSPoint) -> MenuBarItem? {
        guard isOpen, let panel, panel.frame.contains(point) else { return nil }
        let spot = CGPoint(x: point.x - panel.frame.minX, y: panel.frame.maxY - point.y)
        return engine.items.first { $0.section == .hidden && state.frames[$0.key]?.contains(spot) == true }
    }

    private func readAhead() {
        if let item = icon(at: NSEvent.mouseLocation), item.key != state.activeKey { MenuMirror.readAhead(item) }
    }

    private func position() {
        guard let panel else { return }
        let anchorFrame = PanelAnchorScreen.frame(anchor)
        guard let screen = anchorFrame.flatMap(PanelAnchorScreen.of) ?? NSScreen.main else { return }
        let width = panel.frame.width
        let x = (anchorFrame?.maxX ?? screen.frame.maxX - 8) - width + 1
        panel.setTopLeft(x: min(max(x, screen.frame.minX + 8), screen.frame.maxX - width - 8),
                         y: screen.frame.maxY - MenuBarGeometry.menuBarHeight(for: screen) - 5)
    }
}

/// The drawer's content: the hidden icons in menu bar order.
struct DrawerView: View {
    @ObservedObject var engine: LayoutEngine
    @ObservedObject var images: IconImages
    @ObservedObject var state: DrawerState
    let onOpen: (MenuBarItem) -> Void
    /// The pointer moved onto another icon.
    let onPoint: () -> Void
    let onArrange: () -> Void
    let onClose: () -> Void

    private var hidden: [MenuBarItem] {
        engine.inHiddenOrder(engine.items.filter { $0.section == .hidden })
    }

    /// How wide the icons are, to scroll them when they don't fit the screen.
    @State private var iconsWidth: CGFloat = 0

    var body: some View {
        let room = engine.barScreenWidth - 24
        Group {
            if iconsWidth > room {
                // Starts at the right end, nearest the menu bar's own icons.
                ScrollView(.horizontal, showsIndicators: false) { icons }
                    .defaultScrollAnchor(.trailing)
                    .frame(width: room)
            } else {
                icons
            }
        }
        .frame(minHeight: 24)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .perchSurface(Capsule(style: .continuous))
        .fixedSize()
        .padding(1)
        .onPreferenceChange(DrawerIconsWidth.self) { iconsWidth = $0 }
    }

    private var icons: some View {
        HStack(spacing: 0) {
            if hidden.isEmpty {
                Text(engine.hasScanned ? "No hidden icons" : " ")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
            } else {
                ForEach(hidden) { item in
                    DrawerIcon(item: item, image: images.image(for: item), invert: !images.isLight(item),
                               isActive: state.activeKey == item.key, onOpen: { onOpen(item) }, onPoint: onPoint,
                               onMove: { state.frames[item.key] = $0 })
                        .contextMenu { priorityMenu(for: item) }
                }
            }
        }
        .fixedSize()
        .background(GeometryReader { geometry in
            Color.clear.preference(key: DrawerIconsWidth.self, value: geometry.size.width)
        })
    }

    @ViewBuilder
    private func priorityMenu(for item: MenuBarItem) -> some View {
        Text(item.displayName)
        Divider()
        // Already set to show; it's here because the menu bar is full.
        let isWaiting = engine.isWaitingForRoom(item)
        if isWaiting { Text("Hidden until there's room") }
        Button(isWaiting ? "Show Anyway" : "Show in Menu Bar") {
            onClose()
            engine.place(item, before: .divider, shown: true)
        }
        Divider()
        Button("Arrange Icons…", action: onArrange)
    }
}

private struct DrawerIconsWidth: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// What Perch's bar is showing right now.
@MainActor
final class DrawerState: ObservableObject {
    @Published var activeKey: String?
    /// Where each icon is within the bar, from its top left corner.
    var frames: [String: CGRect] = [:]
}

private struct DrawerIcon: View {
    let item: MenuBarItem
    let image: NSImage?
    /// The picture was taken on a light menu bar, so it's dark; Perch's bar is dark.
    let invert: Bool
    let isActive: Bool
    let onOpen: () -> Void
    let onPoint: () -> Void
    /// Where it is within the bar.
    let onMove: (CGRect) -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            Group {
                if let image {
                    // Notched displays have a taller bar; keep the drawer slim anyway.
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .modifier(LightOnDark(active: invert))
                        .frame(height: min(image.size.height, 24))
                        .frame(minWidth: 26)
                } else {
                    ItemIcon(item: item)
                        .frame(width: 18, height: 18)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(isActive ? 0.18 : (hovering ? 0.12 : 0)))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover {
            hovering = $0
            if $0 { onPoint() }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onMove($0) }
        .help(item.displayName)
        .accessibilityLabel(item.displayName)
    }
}

/// Perch's bar and Arrange are always dark, so they stand out over any window.
extension View {
    func perchSurface(_ shape: some InsettableShape) -> some View {
        background {
            shape.fill(Color.black.opacity(0.82))
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        }
        .environment(\.colorScheme, .dark)
    }
}

/// Icon pictures taken on a light menu bar are dark; on Perch's dark surfaces
/// they're turned light, keeping each color's hue (invert, then rotate the hue back).
struct LightOnDark: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        if active {
            content.colorInvert().hueRotation(.degrees(180))
        } else {
            content
        }
    }
}
