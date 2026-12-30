import AppKit
import ApplicationServices
import os

/// Opens a hidden icon right under Perch's bar, without the icon coming into
/// the menu bar and without moving the pointer.
///
/// A hidden icon sits off the left edge of the screen, so when Perch clicks
/// it there, whatever it opens appears off screen too:
/// - a menu: Perch reads it, closes it, and shows the same items as its own
///   menu. Picking one opens the real menu off screen again and presses that item.
/// - a panel (Stats, say): Perch moves the panel under its bar.
@MainActor
enum MenuMirror {
    private nonisolated static let log = Logger(subsystem: "com.georgebrothers.perch", category: "open")

    /// One item of a copied menu.
    struct Entry {
        let title: String
        let enabled: Bool
        let checked: Bool
        let key: String
        let modifiers: NSEvent.ModifierFlags
        let isSeparator: Bool
        let children: [Entry]
        /// Indexes from the top menu down to this item.
        let path: [Int]
        /// Titles along the same path, to check the real menu still matches.
        let titles: [String]
        /// What tells apart each item in each menu along the path (title and
        /// shortcut), as copied.
        let levels: [[String]]
    }

    /// Lets a menu item carry its entry.
    private final class Pick: NSObject {
        let entry: Entry
        init(_ entry: Entry) { self.entry = entry }
    }

    private enum Result {
        case menu([Entry])
        case panel
        case window
        case unreadable
        /// The app stopped answering halfway.
        case stalled
        case nothing
    }

    enum Outcome {
        /// Its menu was shown and you picked an item.
        case picked
        /// Its menu was shown and you closed it without picking.
        case dismissed
        /// It opened a panel, which is now under Perch's bar.
        case panel
        /// It opened an ordinary window on screen by itself (Google Drive, say).
        case window
        /// It opened nothing: its click does something else, like turning Background Sounds on.
        case clicked
        /// It opened something Perch can't copy or move (Wi-Fi's panel, say), and closed it again.
        case failed
    }

    /// Opens a hidden icon with its menu's top-left corner at `point` (screen
    /// coordinates, bottom-left origin). Returns once its menu has closed.
    /// `stillWanted` is asked once the menu is read: Perch's bar may have
    /// closed meanwhile, and then the copy shouldn't pop up on its own.
    static func open(_ item: MenuBarItem, at point: NSPoint,
                     stillWanted: () -> Bool = { true }) async -> Outcome {
        if !isRead(item), uncopyable.contains(mark(item)) { return .failed }
        // Things change, but not in the seconds between pointing and pressing.
        if ahead?.icon != Icon(item) || Date().timeIntervalSince(ahead?.started ?? .distantPast) > 5 {
            ahead = nil
            readAhead(item)
        }
        let entries = await ahead?.entries.value
        // Unless you've gone on to another icon: that one's reading stays.
        if ahead?.icon == Icon(item) { ahead = nil }
        guard stillWanted() else { return .dismissed }
        let result = if let entries { Result.menu(entries) } else { await click(item, at: point) }
        switch result {
        case .menu(let entries):
            guard stillWanted() else { return .dismissed }
            return show(entries, for: item, at: point) ? .picked : .dismissed
        case .panel:
            return .panel
        case .window:
            return .window
        case .nothing:
            log.notice("\(item.displayName, privacy: .public) was clicked and opened nothing")
            return .clicked
        case .stalled:
            return stillWanted() ? .failed : .dismissed
        case .unreadable:
            log.notice("\(item.displayName, privacy: .public) opened something Perch can't copy")
            uncopyable.insert(mark(item))
            UserDefaults.standard.set(Array(uncopyable), forKey: uncopyableKey)
            // Closed meanwhile: don't fall back to revealing the menu bar.
            return stillWanted() ? .failed : .dismissed
        }
    }

    // MARK: - Reading

    /// An icon of an app that's running now.
    private struct Icon: Hashable {
        let key: String
        let pid: pid_t
        init(_ item: MenuBarItem) { (key, pid) = (item.key, item.pid) }
    }

    /// Icons Perch couldn't copy. They go straight to the menu bar next time,
    /// since finding out takes a second.
    private static var uncopyable = Set(UserDefaults.standard.stringArray(forKey: uncopyableKey) ?? [])
    private static let uncopyableKey = "uncopyable"

    /// With the app's version: an update may change what its icon opens.
    private static func mark(_ item: MenuBarItem) -> String {
        let app = NSRunningApplication(processIdentifier: item.pid)?.bundleURL.flatMap(Bundle.init)
        return "\(item.key) \(app?.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")"
    }

    /// The menu of the icon you're pointing at in Perch's bar, so it's there when you click.
    /// `isRead` turns true once there is one.
    private static var ahead: (icon: Icon, started: Date, entries: Task<[Entry]?, Never>, isRead: OSAllocatedUnfairLock<Bool>)?

    static func readAhead(_ item: MenuBarItem) {
        let icon = Icon(item), element = item.element, started = Date()
        if let ahead, ahead.icon == icon, started.timeIntervalSince(ahead.started) < 1 { return }
        let isRead = OSAllocatedUnfairLock(initialState: false)
        let entries = Task.detached(priority: .userInitiated) {
            let entries = closedMenu(of: element)
            isRead.withLock { $0 = entries != nil }
            return entries
        }
        ahead = (icon, started, entries, isRead)
        Task { if await entries.value == nil, ahead?.started == started { ahead = nil } }
    }

    /// It has a menu that's read, or will be in a moment.
    static func isReady(_ item: MenuBarItem) -> Bool { ahead?.icon == Icon(item) }

    /// Its menu is read. While another menu is open nothing on the main actor
    /// moves on, so this asks the reading itself.
    static func isRead(_ item: MenuBarItem) -> Bool { isReady(item) && ahead?.isRead.withLock { $0 } == true }

    /// What's in an icon's menu, without opening it or clicking anything. Asking
    /// makes the app fill the menu in as if it opened. Nil if it has none, or only
    /// makes one when clicked.
    private nonisolated static func closedMenu(of element: AXUIElement) -> [Entry]? {
        AXUIElementSetMessagingTimeout(element, 0.3) // don't wait for an app that's stuck
        guard let menu = menu(of: element), let rows = try? rows(of: menu) else { return nil }
        let entries = entries(rows, path: [], titles: [], levels: [])
        return isReadable(entries) ? entries : nil
    }

    private nonisolated static func menu(of element: AXUIElement) -> AXUIElement? {
        AX.elements(element, kAXChildrenAttribute).first { AX.string($0, kAXRoleAttribute) == "AXMenu" }
    }

    /// Custom views with no titles can't be copied: show the real one instead.
    private nonisolated static func isReadable(_ entries: [Entry]) -> Bool {
        entries.contains { !$0.title.isEmpty || !$0.children.isEmpty }
    }

    private static func click(_ item: MenuBarItem, at point: NSPoint) async -> Result {
        await IconMover.waitForButtons()
        let icon = item.handle, pid = item.pid, screens = NSScreen.topDownFrames
        let origin = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y)
        return await Task.detached(priority: .userInitiated) {
            openOffScreen(icon, pid: pid, panelOrigin: origin, screens: screens)
        }.value
    }

    /// Clicks the hidden icon and sees what opens.
    private nonisolated static func openOffScreen(_ icon: MenuBarItem.Handle, pid: pid_t, panelOrigin: CGPoint,
                                                  screens: [CGRect]) -> Result {
        let element = icon.element
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        AXUIElementSetMessagingTimeout(element, 0.3)
        let windowsBefore = Set(AX.elements(app, kAXWindowsAttribute).map(CFHash))
        let family = family(of: pid)
        let onScreenBefore = windowsOnScreen(of: family, screens: screens)
        let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let offScreenBefore = windowsOffScreen(of: pid, screens: screens)
        var offScreenSince: Date?
        ItemOpener.press(icon)

        // Menus are up within a few hundredths of a second; a window can take a second or more.
        let started = Date()
        while Date().timeIntervalSince(started) < 1.8 {
            if let menu = menu(of: element) {
                let items = try? rows(of: menu)
                _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                closeLeftovers(of: icon, pid: pid, besides: offScreenBefore, screens: screens, isClosing: true)
                guard let items else { return .stalled }
                let entries = entries(items, path: [], titles: [], levels: [])
                return isReadable(entries) ? .menu(entries) : .unreadable
            }
            // A panel that just opened off screen: bring it under Perch's bar.
            for window in AX.elements(app, kAXWindowsAttribute) where !windowsBefore.contains(CFHash(window)) {
                guard let frame = AX.frame(of: window) else { continue }
                // Off screen, or pushed back in at the left edge right under the menu
                // bar (Stats). A window as tall as the screen there is just maximized.
                let isAstray = !screens.contains { $0.intersects(frame) }
                    || screens.contains { abs(frame.minX - $0.minX) < 20 && (0..<60).contains(frame.minY - $0.minY) && frame.height < $0.height * 0.85 }
                guard isAstray else { continue }
                let screen = screens.first { $0.contains(panelOrigin) }
                    ?? screens.first { $0.minX <= panelOrigin.x && panelOrigin.x < $0.maxX } ?? screens.first ?? .zero
                var origin = CGPoint(x: min(panelOrigin.x, screen.maxX - frame.width - 8), y: panelOrigin.y)
                origin.x = max(origin.x, screen.minX + 8)
                if let value = AXValueCreate(.cgPoint, &origin),
                   AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success {
                    // OneDrive says yes and stays where it is.
                    for _ in 0..<40 {
                        if !windowsOnScreen(of: family, screens: screens).subtracting(onScreenBefore).isEmpty { return .panel }
                        usleep(5_000)
                    }
                }
            }
            // It opened a window of its own, closed the one it had, or brought one to the front.
            if windowsOnScreen(of: family, screens: screens) != onScreenBefore { return .window }
            if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front != frontBefore, family.contains(front) {
                return .window
            }
            // Something is open off screen that Accessibility can't read or move.
            if !windowsOffScreen(of: pid, screens: screens).subtracting(offScreenBefore).isEmpty {
                // By the clock: an app that doesn't answer (OneDrive) makes each round slow.
                let since = offScreenSince ?? Date()
                offScreenSince = since
                if Date().timeIntervalSince(since) > 0.3 {
                    closeLeftovers(of: icon, pid: pid, besides: offScreenBefore, screens: screens)
                    return .unreadable
                }
            }
            usleep(Date().timeIntervalSince(started) < 0.3 ? 2_000 : 25_000)
        }
        return .nothing
    }

    /// Makes sure what opened off screen closes: a menu left open there can't
    /// be seen, and would keep icons from moving.
    private nonisolated static func closeLeftovers(of icon: MenuBarItem.Handle, pid: pid_t, besides before: Set<CGWindowID>, screens: [CGRect], isClosing: Bool = false) {
        func isOpen() -> Bool { !windowsOffScreen(of: pid, screens: screens).subtracting(before).isEmpty }
        func waitUntilClosed() -> Bool {
            for _ in 0..<80 {
                if !isOpen() { return true }
                usleep(5_000)
            }
            return !isOpen()
        }
        if isClosing ? waitUntilClosed() : !isOpen() { return }
        ItemOpener.press(icon)
        _ = waitUntilClosed()
    }

    /// Menus and panels an app has open where no screen shows them.
    private nonisolated static func windowsOffScreen(of pid: pid_t, screens: [CGRect]) -> Set<CGWindowID> {
        Set(WindowInfo.visible().filter { window in
            window.owner == pid && (1..<200).contains(window.layer) && window.frame.width > 60 && window.frame.height > 40
                && !screens.contains { $0.intersects(window.frame) }
        }.map(\.id))
    }

    /// The process and the ones that belong with it: a menu bar helper
    /// ("com.google.GeminiMacOS.launcher") often opens its main app's window.
    private nonisolated static func family(of pid: pid_t) -> Set<pid_t> {
        guard let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return [pid] }
        return Set(NSWorkspace.shared.runningApplications.filter { app in
            guard let other = app.bundleIdentifier else { return false }
            return other == id || other.hasPrefix(id + ".") || id.hasPrefix(other + ".")
        }.map(\.processIdentifier)).union([pid])
    }

    /// The app's windows that are on some screen, leaving out ones too small to be something it opened.
    private nonisolated static func windowsOnScreen(of family: Set<pid_t>, screens: [CGRect]) -> Set<CGWindowID> {
        Set(WindowInfo.visible().filter { window in
            family.contains(window.owner) && window.frame.width > 60 && window.frame.height > 40
                && screens.contains { $0.contains(CGPoint(x: window.frame.midX, y: window.frame.midY)) }
        }.map(\.id))
    }

    /// A menu item as Accessibility has it now.
    private struct Row {
        let element: AXUIElement
        var title = "", enabled = true, checked = false, key = "", modifiers = 0
        var submenu: AXUIElement?
        var rows: [Row] = []

        /// Title and shortcut: two items can share a title ("Disconnect") but
        /// not usually both. A checkmark isn't part of it; it flips.
        var signature: String { "\(title)\u{1F}\(key)\u{1F}\(key.isEmpty ? 0 : modifiers)" }

        /// The same plus the checkmark and everything in its submenus, for
        /// telling twins apart: if two "Disconnect" rows (or two "Connection"
        /// submenus) swapped, only these show it.
        var markedSignature: String {
            signature + "\u{1F}" + (checked ? "1" : "0") + "\u{1F}" + rows.map(\.markedSignature).joined(separator: "\u{1E}")
        }
    }

    private struct Stalled: Error {}

    /// A menu's items, and the ones in its submenus. Half a menu is no use, so it
    /// throws if the app stops answering, or if there's no end to it (a menu can list a disk).
    private nonisolated static func rows(of menu: AXUIElement, until deadline: Date = Date().addingTimeInterval(1)) throws -> [Row] {
        AXUIElementSetMessagingTimeout(menu, 0.5)
        guard let items = AX.values(menu, [kAXChildrenAttribute]) else { throw Stalled() }
        return try (items[0] as? [AXUIElement] ?? []).map { element in
            AXUIElementSetMessagingTimeout(element, 0.5)
            guard Date() < deadline,
                  let values = AX.values(element, [kAXTitleAttribute, kAXEnabledAttribute, "AXMenuItemMarkChar", "AXMenuItemCmdChar",
                                                   "AXMenuItemCmdModifiers", kAXChildrenAttribute]) else { throw Stalled() }
            var row = Row(element: element)
            row.title = values[0] as? String ?? ""
            row.enabled = values[1] as? Bool ?? true
            row.checked = !(values[2] as? String ?? "").isEmpty
            row.key = values[3] as? String ?? ""
            row.modifiers = values[4] as? Int ?? 0
            row.submenu = (values[5] as? [AXUIElement])?.first { AX.string($0, kAXRoleAttribute) == "AXMenu" }
            if let submenu = row.submenu { row.rows = try rows(of: submenu, until: deadline) }
            return row
        }
    }

    private nonisolated static func entries(_ rows: [Row], path: [Int], titles: [String], levels: [[String]]) -> [Entry] {
        let levels = levels + [rows.map(\.markedSignature)]
        return rows.enumerated().map { index, row in
            var modifiers: NSEvent.ModifierFlags = row.modifiers & 8 == 0 ? [.command] : []
            if row.modifiers & 1 != 0 { modifiers.insert(.shift) }
            if row.modifiers & 2 != 0 { modifiers.insert(.option) }
            if row.modifiers & 4 != 0 { modifiers.insert(.control) }
            return Entry(
                title: row.title,
                enabled: row.enabled,
                checked: row.checked,
                key: row.key,
                modifiers: modifiers,
                isSeparator: row.title.isEmpty && !row.enabled && row.submenu == nil,
                children: entries(row.rows, path: path + [index], titles: titles + [row.title], levels: levels),
                path: path + [index],
                titles: titles + [row.title],
                levels: levels
            )
        }
    }

    // MARK: - Showing

    /// Keeps the handler alive while its menu is up (menu items hold targets weakly).
    private static var handler: Handler?
    private static weak var shown: NSMenu?

    /// Closes the copied menu that's open, at once, to make way for the next one. False if none is.
    static func dismiss() -> Bool {
        shown?.cancelTrackingWithoutAnimation()
        return shown != nil
    }

    /// Shows the copied menu until it closes. True if you picked an item.
    private static func show(_ entries: [Entry], for item: MenuBarItem, at point: NSPoint) -> Bool {
        let handler = Handler(item: item)
        self.handler = handler
        let menu = NSMenu()
        add(entries, to: menu, handler: handler)
        shown = menu
        defer { shown = nil }
        menu.popUp(positioning: nil, at: point, in: nil)
        return handler.picked
    }

    private static func add(_ entries: [Entry], to menu: NSMenu, handler: Handler) {
        menu.autoenablesItems = false
        for entry in entries {
            if entry.isSeparator {
                menu.addItem(.separator())
                continue
            }
            let menuItem = NSMenuItem(title: entry.title, action: nil, keyEquivalent: entry.key.lowercased())
            menuItem.keyEquivalentModifierMask = entry.modifiers
            menuItem.isEnabled = entry.enabled
            menuItem.state = entry.checked ? .on : .off
            if entry.children.isEmpty {
                menuItem.target = handler
                menuItem.action = #selector(Handler.pick(_:))
                menuItem.representedObject = Pick(entry)
            } else {
                let submenu = NSMenu(title: entry.title)
                add(entry.children, to: submenu, handler: handler)
                menuItem.submenu = submenu
            }
            menu.addItem(menuItem)
        }
    }

    private final class Handler: NSObject {
        let item: MenuBarItem
        private(set) var picked = false

        init(item: MenuBarItem) {
            self.item = item
        }

        @objc func pick(_ sender: NSMenuItem) {
            guard let entry = (sender.representedObject as? Pick)?.entry else { return }
            picked = true
            let icon = item.handle, pid = item.pid, screens = NSScreen.topDownFrames
            Task.detached(priority: .userInitiated) {
                MenuMirror.press(entry, in: icon, pid: pid, screens: screens)
            }
        }
    }

    /// Back to just the title and shortcut.
    private nonisolated static func unmarked(_ signature: String) -> String {
        signature.split(separator: "\u{1F}", omittingEmptySubsequences: false).prefix(3).joined(separator: "\u{1F}")
    }

    /// Presses the item `entry` copied: in the closed menu, or if the app only
    /// makes one when clicked, off screen in the open one.
    private nonisolated static func press(_ entry: Entry, in icon: MenuBarItem.Handle, pid: pid_t, screens: [CGRect]) {
        let element = icon.element
        AXUIElementSetMessagingTimeout(element, 0.3)
        var menu = menu(of: element)
        if menu == nil {
            let before = windowsOffScreen(of: pid, screens: screens)
            ItemOpener.press(icon)
            let started = Date()
            while menu == nil, Date().timeIntervalSince(started) < 1.8 {
                usleep(5_000)
                menu = Self.menu(of: element)
            }
            if menu == nil {
                log.error("the menu didn't open again")
                return closeLeftovers(of: icon, pid: pid, besides: before, screens: screens)
            }
        }
        guard let top = menu else { return }
        var items = (try? rows(of: top)) ?? []
        for (depth, index) in entry.path.enumerated() {
            let isLast = depth == entry.path.count - 1
            // The menu may have changed since it was copied (an app can
            // reorder its submenus, or list disks that come and go). Take the
            // one item with the title and shortcut it had, if that's unique
            // both now and in the copy (if the one you picked is gone, its twin
            // isn't it). With no title, or twins, only if this menu is exactly
            // as copied. Never a guess.
            let title = entry.titles[depth]
            let copiedMarked = entry.levels[depth]
            let copied = copiedMarked.map(unmarked)
            let picked = index < copied.count ? copied[index] : nil
            let nowMarked = items.map(\.markedSignature)
            let now = nowMarked.map(unmarked)
            let matches = items.indices.filter { now[$0] == picked }
            var found: Row?
            if !title.isEmpty, let picked, matches.count == 1, copied.filter({ $0 == picked }).count == 1 {
                found = items[matches[0]]
            } else if nowMarked == copiedMarked, index < items.count {
                found = items[index]
            }
            guard let next = found else { break }
            if isLast {
                AXUIElementSetMessagingTimeout(next.element, 0.5)
                let result = AXUIElementPerformAction(next.element, kAXPressAction as CFString)
                log.notice("picked a menu item (\(result.rawValue, privacy: .public))")
                if result == .success { return }
                // Turned off since it was copied, say: don't leave the menu open off screen.
                break
            }
            items = next.rows
        }
        // Couldn't find it: close the menu rather than leave it open off screen.
        log.notice("couldn't find the picked menu item; closing the menu")
        _ = AXUIElementPerformAction(top, kAXCancelAction as CFString)
    }
}
