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
    /// Bumped on every open, so a click from an earlier opening can tell it's stale.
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
        panel?.layoutIfNeeded()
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
        panel.orderOut(nil)
        panel.stopWatching()
        state.pointed = nil
    }

    private func makePanel() -> PerchPanel {
        let view = DrawerView(
            engine: engine,
            images: images,
            state: state,
            onOpen: { [weak self] item, minX in self?.openItem(item, minX: minX) },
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
        panel.onMouseDown = { [weak self] event in
            guard let self, event.type == .leftMouseDown, !event.modifierFlags.contains(.control), self.state.activeKey == nil,
                  let (item, minX) = self.state.pointed, MenuMirror.isReady(item) else { return false }
            self.openItem(item, minX: minX)
            return true
        }
        return panel
    }

    private func openItem(_ item: MenuBarItem, minX: CGFloat) {
        guard let panel, state.activeKey == nil else { return }
        // The menu drops from the clicked icon, just under Perch's bar,
        // which stays open like the menu bar does.
        let point = NSPoint(x: panel.frame.minX + minX, y: panel.frame.minY - 2)
        state.activeKey = item.key
        Task {
            let shouldClose = await onOpenItem?(item, point) ?? true
            state.activeKey = nil
            if shouldClose { close() } else { readAhead() }
        }
    }

    private func readAhead() {
        if isOpen, state.activeKey == nil, let item = state.pointed?.item { MenuMirror.readAhead(item) }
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
    /// The icon, and its left edge within the bar.
    let onOpen: (MenuBarItem, CGFloat) -> Void
    /// The pointer moved onto another icon, or off them.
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
                               isActive: state.activeKey == item.key, onOpen: onOpen, onPoint: { point(at: item, minX: $0) })
                        .contextMenu { priorityMenu(for: item) }
                }
            }
        }
        .fixedSize()
        .background(GeometryReader { geometry in
            Color.clear.preference(key: DrawerIconsWidth.self, value: geometry.size.width)
        })
    }

    private func point(at item: MenuBarItem, minX: CGFloat?) {
        if let minX { state.pointed = (item, minX) } else if state.pointed?.item.key == item.key { state.pointed = nil }
        onPoint()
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
    /// The icon under the pointer, and its left edge within the bar.
    var pointed: (item: MenuBarItem, minX: CGFloat)?
}

private struct DrawerIcon: View {
    let item: MenuBarItem
    let image: NSImage?
    /// The picture was taken on a light menu bar, so it's dark; Perch's bar is dark.
    let invert: Bool
    let isActive: Bool
    let onOpen: (MenuBarItem, CGFloat) -> Void
    /// Its left edge when the pointer comes, nil when it goes.
    let onPoint: (CGFloat?) -> Void
    @State private var hovering = false
    @State private var minX: CGFloat = 0

    var body: some View {
        Button { onOpen(item, minX) } label: {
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
            onPoint($0 ? minX : nil)
        }
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear { minX = geometry.frame(in: .global).minX }
                .onChange(of: geometry.frame(in: .global).minX) { _, x in minX = x }
        })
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
