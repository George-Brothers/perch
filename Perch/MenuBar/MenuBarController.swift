import AppKit
import Combine
import os

/// Owns Perch's two menu bar items and hides or reveals the hidden icons.
///
/// Left to right the bar reads:
///
///     [hidden icons] │ [shown icons] 🐦 [Control Center, clock]
///
/// The 🐦 is optional (in Settings): it can be a thin line, or nothing
/// at all. Clicking empty menu bar space does the same as clicking it.
///
/// macOS has no API for hiding another app's icon. Instead the │ divider is a
/// status item that Perch stretches to 10,000 points wide. Everything to its
/// left gets pushed off the screen. Shrinking it brings those icons back.
/// Perch's own icon starts next to Control Center, so a crowded bar can never
/// push it behind the notch.
@MainActor
final class MenuBarController: NSObject, ObservableObject {
    /// The names macOS saves the spots of Perch's items under. Earlier versions
    /// switched between two for each, so use whichever one is saved.
    private enum Autosave {
        static let perchNames = ["PerchIcon", "PerchIconB"]
        static let dividerNames = ["PerchHiddenDivider", "PerchHiddenDividerB"]
        private static let perchKey = "perchItemName"
        private static let dividerKey = "dividerItemName"

        static var perch: String { current(perchNames, perchKey) }
        static var hidden: String { current(dividerNames, dividerKey) }

        private static func current(_ names: [String], _ key: String) -> String {
            UserDefaults.standard.string(forKey: key).flatMap { names.contains($0) ? $0 : nil } ?? names[0]
        }
    }

    /// macOS orders status items by a saved "preferred position": smaller means
    /// further right. Before the first launch, this puts Perch's item just left
    /// of Control Center and the divider left of every icon, so nothing is
    /// hidden until there's no room for it.
    private static var seededPositions: [String: Double] {
        [Autosave.perch: 100, Autosave.hidden: 20_000]
    }

    private static let collapsedLength: CGFloat = 10_000
    /// Starting width; the real width hugs the icon (see `updatePerchIcon`).
    private static let perchLength: CGFloat = 12
    private static let dividerLength: CGFloat = 4

    /// Every icon is showing. Otherwise the hidden ones are off screen.
    @Published private(set) var isRevealed = true

    var openArrange: (() -> Void)?
    /// Called once Perch's items are placed and the first hide is done.
    var onReady: (() -> Void)?
    /// Something right of the divider appeared, went or changed width: a Live
    /// Activity, say, which macOS adds without any app launching. What fits
    /// may have changed.
    var onBarChange: (() -> Void)?
    /// Opens or closes Perch's bar. Returns false if it can't open (no Accessibility).
    var toggleDrawer: (() -> Bool)?
    /// Runs once at launch while everything is still showing, before the first hide.
    var beforeFirstHide: (() async -> Void)?

    /// Where Perch's panels hang from: Perch's own item, or when there's
    /// nothing in the bar, the spot where the hidden icons start.
    var anchor: PanelAnchor {
        { [weak self] in self?.anchorFrame() }
    }

    /// False until Perch has Accessibility. Without it Perch can't tell empty
    /// menu bar space from an icon, so its icon stays in the bar.
    var hasAccessibility = AXIsProcessTrusted() {
        didSet {
            guard hasAccessibility != oldValue else { return }
            updatePerchIcon()
            if hasAccessibility, waitsForAccessibility {
                waitsForAccessibility = false
                firstHide()
            } else if !hasAccessibility {
                // Perch can no longer see the icons or open hidden ones: show
                // them all, and hide again once the permission is back.
                waitsForAccessibility = true
                hasPlaced = false
                reveal()
            }
        }
    }

    /// Perch started without Accessibility, so it hasn't hidden anything yet.
    private var waitsForAccessibility = false
    /// Perch's items are in the bar and it can see the icons, so hiding is safe.
    private var hasPlaced = false

    /// What's in the bar for Perch right now.
    private var barItem: PerchBarItem { hasAccessibility ? preferences.barItem : .icon }

    private let preferences: Preferences
    private let log = Logger(subsystem: "com.georgebrothers.perch", category: "menubar")
    private var perchItem: NSStatusItem!
    private var hiddenDivider: NSStatusItem!
    private var cancellables = Set<AnyCancellable>()
    private var placementAttempts = 0
    private var barClickMonitor: Any?
    private var appObserver: NSObjectProtocol?
    /// You pressed ⌘ and the mouse in the menu bar: moving an icon, most likely.
    var onDrag: (() -> Void)?
    /// Closes Perch's bar and Arrange.
    var closePanels: (() -> Void)?
    /// When an app last opened a menu and when it closed, in event time.
    private var menuTracking: (began: TimeInterval, ended: TimeInterval) = (0, 0)
    private var dividerMoveObserver: NSObjectProtocol?
    /// The divider's right edge when last seen, in screen points.
    private var dividerRightEdge: CGFloat?
    /// Perch just moved one of its own items; the bar is still settling, and
    /// what moves until then is Perch's doing, not a new icon.
    private var settlesAt = Date.distantPast

    init(preferences: Preferences) {
        self.preferences = preferences
        super.init()
        seedPositionsIfNeeded()
        createItems()
        observePreferences()
        watchEmptyBarClicks()
        collapseOncePlaced()
    }

    // MARK: - Showing and hiding

    /// Shows every icon in the bar: at launch, to picture icons for Perch's
    /// bar, and when Accessibility is turned off or exact pictures are turned on.
    func reveal() {
        isRevealed = true
        apply()
    }

    func collapse() {
        // Every caller, not just the bird: without Accessibility, or before the
        // divider has a real spot, hiding could hide the icons you want.
        guard hasAccessibility, hasPlaced else {
            log.notice("not hiding: Perch hasn't placed the divider with Accessibility yet")
            reveal()
            return
        }
        isRevealed = false
        apply()
    }

    // MARK: - Geometry for the layout engine

    /// The divider's frame in screen coordinates (top-left origin), while revealed.
    func dividerFrame() -> CGRect? { screenFrame(of: hiddenDivider) }

    /// Perch's item's frame in screen coordinates (top-left origin), or nil
    /// when it isn't in the bar.
    func perchFrame() -> CGRect? { perchItem.isVisible ? screenFrame(of: perchItem) : nil }

    /// The display whose menu bar holds Perch's items.
    var screen: NSScreen? {
        if perchItem.isVisible, let screen = perchItem.button?.window?.screen { return screen }
        return PanelAnchorScreen.frame(anchor).flatMap(PanelAnchorScreen.of) ?? NSScreen.main
    }

    /// Bottom-left origin, like window frames. The divider's right edge is
    /// where the hidden icons end, even while it's stretched off screen.
    private func anchorFrame() -> NSRect? {
        if perchItem.isVisible, let frame = perchItem.button?.window?.frame, frame.height > 0 { return frame }
        guard let frame = hiddenDivider.button?.window?.frame, frame.height > 0 else { return nil }
        return NSRect(x: frame.maxX - 1, y: frame.minY, width: 1, height: frame.height)
    }

    // MARK: - Items

    private func createItems() {
        perchItem = makeItem(Autosave.perch, length: Self.perchLength, label: "Perch")
        perchItem.button?.toolTip = "Click for hidden icons. Right-click to arrange."
        hiddenDivider = makeItem(Autosave.hidden, length: Self.dividerLength, label: "Perch divider")
        watchDivider()
        apply()
    }

    private func makeItem(_ name: String, length: CGFloat, label: String) -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: length)
        item.autosaveName = name
        if let button = item.button {
            button.target = self
            button.action = #selector(itemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel(label)
        }
        return item
    }

    /// How long the bar takes to finish sliding icons around after Perch moves an item.
    private static let settleTime: TimeInterval = 2

    /// macOS lines the icons up from the right, so the divider's right edge
    /// moves only when the icons right of it change: one appears or goes, or
    /// one changes width. Perch growing or shrinking the divider itself moves
    /// its left edge, not this one. It costs nothing: AppKit reports it.
    private func watchDivider() {
        settlesAt = Date().addingTimeInterval(Self.settleTime)
        guard let window = hiddenDivider.button?.window else { return }
        dividerMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                let edge = window.frame.maxX
                defer { self.dividerRightEdge = edge }
                guard Date() >= self.settlesAt,
                      let last = self.dividerRightEdge, abs(edge - last) > 0.5 else { return }
                self.log.debug("the icons right of the divider changed")
                self.onBarChange?()
            }
        }
    }

    /// The layout engine is about to move an icon: the changes that follow are Perch's doing.
    func barWillChange() { settlesAt = Date().addingTimeInterval(Self.settleTime) }

    /// The moves are done; anything that changes from here on is news again.
    func barSettled() {
        settlesAt = Date().addingTimeInterval(0.3)
        dividerRightEdge = hiddenDivider.button?.window?.frame.maxX
    }

    private func apply() {
        if isRevealed {
            hiddenDivider.length = Self.dividerLength
            hiddenDivider.button?.image = Self.dividerImage
            hiddenDivider.button?.toolTip = "Click to hide icons. Right-click to arrange."
        } else {
            hiddenDivider.button?.image = nil
            hiddenDivider.length = Self.collapsedLength
            // Collapsed, it spans the empty part of the menu bar; no tooltip there.
            hiddenDivider.button?.toolTip = nil
        }
        updatePerchIcon()
    }

    private func updatePerchIcon() {
        guard let button = perchItem.button else { return }
        let item = barItem
        let visible = item != .none
        if perchItem.isVisible != visible { perchItem.isVisible = visible }
        switch item {
        case .none:
            return
        case .line:
            button.image = Self.lineImage(alpha: isRevealed ? 0.9 : 0.6)
            perchItem.length = Self.lineImageWidth
            return
        case .icon:
            break
        }
        let name = preferences.iconStyle.symbolName(revealed: isRevealed)
        // Small and tight: Perch should take as little of the bar as possible.
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        let image = (NSImage(systemSymbolName: name, accessibilityDescription: "Perch")
            ?? NSImage(systemSymbolName: "circle", accessibilityDescription: "Perch"))?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        button.image = image
        if let width = image?.size.width {
            perchItem.length = ceil(width)
        }
    }

    private static let lineImageWidth: CGFloat = 6

    /// Perch's item as a line: a little taller and bolder than the divider,
    /// so it reads as something to click.
    private static func lineImage(alpha: CGFloat) -> NSImage {
        let image = line(size: NSSize(width: lineImageWidth, height: 14), inset: 1, thickness: 2, alpha: alpha)
        image.accessibilityDescription = "Perch"
        return image
    }

    private static let dividerImage = line(size: NSSize(width: 4, height: 12), inset: 1.5, thickness: 1.5, alpha: 0.55)

    private static func line(size: NSSize, inset: CGFloat, thickness: CGFloat, alpha: CGFloat) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: rect.midX, y: inset))
            path.line(to: NSPoint(x: rect.midX, y: rect.maxY - inset))
            path.lineWidth = thickness
            path.lineCapStyle = .round
            NSColor.black.withAlphaComponent(alpha).setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Placement

    private static func positionKey(_ name: String) -> String {
        "NSStatusItem Preferred Position \(name)"
    }

    private func seedPositionsIfNeeded() {
        let defaults = UserDefaults.standard
        for (name, position) in Self.seededPositions where defaults.object(forKey: Self.positionKey(name)) == nil {
            defaults.set(position, forKey: Self.positionKey(name))
        }
    }

    /// macOS lays the items out a moment after they're created. Until then their
    /// frames are empty, so wait for real frames (up to about 3 seconds).
    private func collapseOncePlaced() {
        placementAttempts = 0
        // Always async, so `onReady` is wired up before it can fire.
        DispatchQueue.main.async { [weak self] in self?.waitForPlacement() }
    }

    private func waitForPlacement() {
        let placed = screenFrame(of: hiddenDivider) != nil
            && (!perchItem.isVisible || screenFrame(of: perchItem) != nil)
        if placed || placementAttempts >= 12 {
            Task {
                if let beforeFirstHide {
                    await beforeFirstHide()
                    self.beforeFirstHide = nil
                }
                // Without Accessibility Perch can't see where icons are, so
                // hiding would hide nearly all of them. Wait for the permission.
                guard hasAccessibility else {
                    log.notice("staying revealed until Perch has Accessibility")
                    waitsForAccessibility = true
                    return
                }
                firstHide()
            }
            return
        }
        placementAttempts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.waitForPlacement() }
    }

    /// Hides what's left of the divider, then lets the layout engine check
    /// that everything is on the right side of it.
    private func firstHide() {
        guard hasAccessibility else { return }
        hasPlaced = true
        collapse()
        onReady?()
    }

    /// Item frame converted to screen coordinates with a top-left origin,
    /// the same space Accessibility and mouse events use.
    private func screenFrame(of item: NSStatusItem) -> CGRect? {
        guard let frame = item.button?.window?.frame, frame.height > 0 else { return nil }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? frame.maxY
        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    // MARK: - Clicks and menu

    /// Perch's item or its divider was clicked. Revealed, the divider is the
    /// thin line; collapsed, it stretches under empty menu bar space, so a
    /// click there may land on it.
    @objc private func itemClicked(_ sender: NSStatusBarButton) { clicked(NSApp.currentEvent) }

    /// Click: show or hide icons (or the drawer). Right-click, Control-click
    /// or Option-click: Arrange, which also holds Settings and Quit.
    private func clicked(_ event: NSEvent?) {
        Self.wantsArrange(event) ? openArrange?() : menuToggle()
    }

    private static func wantsArrange(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        return event.type == .rightMouseUp || event.type == .rightMouseDown
            || event.modifierFlags.contains(.control) || event.modifierFlags.contains(.option)
    }

    /// Empty menu bar space works like Perch's item: click to show or hide,
    /// right-click to arrange. A global monitor only sees clicks meant for
    /// other apps. Between clicks, Perch only learns how wide an app's menus
    /// are when you switch to it, so a click needs no asking around.
    private func watchEmptyBarClicks() {
        if let app = NSWorkspace.shared.menuBarOwningApplication { MenuBarGeometry.learnMenus(of: app.processIdentifier) }
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.activationPolicy == .regular else { return }
            MainActor.assumeIsolated {
                MenuBarGeometry.learnMenus(of: app.processIdentifier)
                // One that just opened may still be adding menus.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MenuBarGeometry.learnMenus(of: app.processIdentifier) }
            }
        }
        for (name, action) in [("begin", #selector(menuBegan)), ("end", #selector(menuEnded))] {
            DistributedNotificationCenter.default().addObserver(
                self, selector: action, name: .init("com.apple.HIToolbox.\(name)MenuTrackingNotification"),
                object: nil, suspensionBehavior: .deliverImmediately)
        }
        barClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard !IconMover.isOwn(event) else { return }
                self?.barClicked(event)
            }
        }
    }

    private func barClicked(_ event: NSEvent) {
        if event.modifierFlags.contains(.command), MenuBarGeometry.isInMenuBar(event.locationInWindow) { onDrag?() }
        // Not ⌘-drags. And the click may be closing a menu.
        guard !event.modifierFlags.contains(.command), !closedMenu(event),
              MenuBarGeometry.isInMenuBar(event.locationInWindow), !MenuBarGeometry.isMenuOpen() else { return }
        // The app's menus may have changed since the last time.
        defer { if let app = NSWorkspace.shared.menuBarOwningApplication { MenuBarGeometry.learnMenus(of: app.processIdentifier) } }
        guard MenuBarGeometry.isEmptyMenuBarSpace(event.locationInWindow) else { return }
        clicked(event)
        // If the click opened one of them after all, that wins.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            if MenuBarGeometry.isMenuOpen(besidesPerchs: true) { self?.closePanels?() }
        }
    }

    @objc private func menuBegan() { menuTracking = (ProcessInfo.processInfo.systemUptime, .infinity) }
    @objc private func menuEnded() { menuTracking.ended = ProcessInfo.processInfo.systemUptime }

    /// Whether this click closed an app's menu. Finder's is off the screen
    /// before Perch hears of the click.
    private func closedMenu(_ event: NSEvent) -> Bool {
        guard menuTracking.began < event.timestamp, menuTracking.ended >= event.timestamp else { return false }
        // An app that quit with its menu open never says it closed. Don't wait for it twice.
        if menuTracking.ended == .infinity { menuTracking.ended = event.timestamp }
        return true
    }

    /// Opens or closes Perch's bar. If the menu bar is showing everything
    /// (only right after launch), a click hides the extras instead.
    private func menuToggle() {
        if isRevealed {
            // Without Accessibility, or before the divider has a real spot,
            // hiding could hide the icons you want; Arrange explains instead.
            if hasAccessibility && hasPlaced { collapse() } else { openArrange?() }
        } else if toggleDrawer?() != true {
            openArrange?()
        }
    }

    // MARK: - Preferences

    private func observePreferences() {
        preferences.$iconStyle.map { _ in () }
            .merge(with: preferences.$barItem.map { _ in () })
            .dropFirst(2)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updatePerchIcon() }
            }
            .store(in: &cancellables)
    }
}
