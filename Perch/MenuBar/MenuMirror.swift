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

    /// What a copied item needs to press the real one.
    private final class Pick: NSObject {
        let path: [Int]
        let titles: [String]
        let levels: [[String]]
        init(path: [Int], titles: [String], levels: [[String]]) {
            self.path = path
            self.titles = titles
            self.levels = levels
        }
    }

    private enum Result {
        case menu([Entry])
        case panel
        case window
        case unreadable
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
        await IconMover.waitForButtons()
        let element = item.element
        let pid = item.pid
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let screens = screenFrames()
        let target = CGPoint(x: point.x, y: primaryHeight - point.y)
        let result = await Task.detached(priority: .userInitiated) {
            openOffScreen(element, pid: pid, panelOrigin: target, screens: screens)
        }.value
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
        case .unreadable:
            log.notice("\(item.displayName, privacy: .public) opened something Perch can't copy")
            // Closed meanwhile: don't fall back to revealing the menu bar.
            return stillWanted() ? .failed : .dismissed
        }
    }

    /// Every screen, with a top-left origin like Accessibility.
    private nonisolated static func screenFrames() -> [CGRect] {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSScreen.screens.map { screen in
            CGRect(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY,
                   width: screen.frame.width, height: screen.frame.height)
        }
    }

    // MARK: - Reading

    private nonisolated static func openOffScreen(_ element: AXUIElement, pid: pid_t, panelOrigin: CGPoint,
                                                  screens: [CGRect]) -> Result {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        AXUIElementSetMessagingTimeout(element, 0.3)
        let windowsBefore = Set(AX.elements(app, kAXWindowsAttribute).map(CFHash))
        let family = family(of: pid)
        let onScreenBefore = windowsOnScreen(of: family, screens: screens)
        let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let offScreenBefore = windowsOffScreen(of: pid, screens: screens)
        var offScreenSince: Date?
        ItemOpener.press(element)

        // Menus are up within a few hundredths of a second; a window can take a second or more.
        for _ in 0..<70 {
            if let menu = AX.elements(element, kAXChildrenAttribute).first(where: { AX.string($0, kAXRoleAttribute) == "AXMenu" }) {
                let entries = read(menu, path: [], titles: [], levels: [])
                _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                closeLeftovers(of: element, pid: pid, besides: offScreenBefore, screens: screens, isClosing: true)
                // Custom views with no titles can't be copied: show the real one instead.
                return entries.contains { !$0.title.isEmpty || !$0.children.isEmpty } ? .menu(entries) : .unreadable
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
                    for _ in 0..<8 {
                        if !windowsOnScreen(of: family, screens: screens).subtracting(onScreenBefore).isEmpty { return .panel }
                        usleep(25_000)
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
                    closeLeftovers(of: element, pid: pid, besides: offScreenBefore, screens: screens)
                    return .unreadable
                }
            }
            usleep(25_000)
        }
        return .nothing
    }

    /// Makes sure what opened off screen closes: a menu left open there can't
    /// be seen, and would keep icons from moving.
    private nonisolated static func closeLeftovers(of element: AXUIElement, pid: pid_t, besides before: Set<Int>, screens: [CGRect], isClosing: Bool = false) {
        func isOpen() -> Bool { !windowsOffScreen(of: pid, screens: screens).subtracting(before).isEmpty }
        if isClosing { for _ in 0..<16 where isOpen() { usleep(25_000) } }
        guard isOpen() else { return }
        ItemOpener.press(element)
        for _ in 0..<16 where isOpen() { usleep(25_000) }
    }

    /// Menus and panels an app has open where no screen shows them.
    private nonisolated static func windowsOffScreen(of pid: pid_t, screens: [CGRect]) -> Set<Int> {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return Set((list as? [[String: Any]] ?? []).compactMap { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let layer = window[kCGWindowLayer as String] as? Int, layer > 0, layer < 200,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.width > 60, frame.height > 40,
                  !screens.contains(where: { $0.intersects(frame) })
            else { return nil }
            return window[kCGWindowNumber as String] as? Int
        })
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
    private nonisolated static func windowsOnScreen(of family: Set<pid_t>, screens: [CGRect]) -> Set<Int> {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return Set((list as? [[String: Any]] ?? []).compactMap { window in
            guard let owner = window[kCGWindowOwnerPID as String] as? pid_t, family.contains(owner),
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.width > 60, frame.height > 40,
                  screens.contains(where: { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) })
            else { return nil }
            return window[kCGWindowNumber as String] as? Int
        })
    }

    private nonisolated static func read(_ menu: AXUIElement, path: [Int], titles: [String], levels: [[String]]) -> [Entry] {
        let children = AX.elements(menu, kAXChildrenAttribute)
        let levels = levels + [children.map(markedSignature)]
        return children.enumerated().map { index, element in
            let title = AX.string(element, kAXTitleAttribute) ?? ""
            let enabled = AX.raw(element, kAXEnabledAttribute) as? Bool ?? true
            let submenu = AX.elements(element, kAXChildrenAttribute).first { AX.string($0, kAXRoleAttribute) == "AXMenu" }
            let rawModifiers = AX.raw(element, "AXMenuItemCmdModifiers") as? Int ?? 0
            var modifiers: NSEvent.ModifierFlags = rawModifiers & 8 == 0 ? [.command] : []
            if rawModifiers & 1 != 0 { modifiers.insert(.shift) }
            if rawModifiers & 2 != 0 { modifiers.insert(.option) }
            if rawModifiers & 4 != 0 { modifiers.insert(.control) }
            return Entry(
                title: title,
                enabled: enabled,
                checked: !(AX.string(element, "AXMenuItemMarkChar") ?? "").isEmpty,
                key: AX.string(element, "AXMenuItemCmdChar") ?? "",
                modifiers: modifiers,
                isSeparator: title.isEmpty && !enabled && submenu == nil,
                children: submenu.map { read($0, path: path + [index], titles: titles + [title], levels: levels) } ?? [],
                path: path + [index],
                titles: titles + [title],
                levels: levels
            )
        }
    }

    // MARK: - Showing

    /// Keeps the handler alive while its menu is up (menu items hold targets weakly).
    private static var handler: Handler?

    /// Shows the copied menu until it closes. True if you picked an item.
    private static func show(_ entries: [Entry], for item: MenuBarItem, at point: NSPoint) -> Bool {
        let handler = Handler(item: item)
        self.handler = handler
        let menu = NSMenu()
        add(entries, to: menu, handler: handler)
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
                menuItem.representedObject = Pick(path: entry.path, titles: entry.titles, levels: entry.levels)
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
            guard let pick = sender.representedObject as? Pick else { return }
            picked = true
            let element = item.element, pid = item.pid, screens = MenuMirror.screenFrames()
            let path = pick.path, titles = pick.titles, levels = pick.levels
            Task.detached(priority: .userInitiated) {
                MenuMirror.press(path: path, titles: titles, levels: levels, in: element, pid: pid, screens: screens)
            }
        }
    }

    /// An item's title and shortcut: two items can share a title ("Disconnect")
    /// but not usually both. A checkmark isn't part of it; it flips.
    private nonisolated static func signature(_ element: AXUIElement) -> String {
        let title = AX.string(element, kAXTitleAttribute) ?? ""
        let key = AX.string(element, "AXMenuItemCmdChar") ?? ""
        let modifiers = AX.raw(element, "AXMenuItemCmdModifiers") as? Int ?? 0
        return "\(title)\u{1F}\(key)\u{1F}\(key.isEmpty ? 0 : modifiers)"
    }

    /// The same plus the checkmark and, for a submenu, what's in it, for
    /// telling twins apart: if two "Disconnect" rows (or two "Connection"
    /// submenus) swapped, only these show it.
    private nonisolated static func markedSignature(_ element: AXUIElement) -> String {
        let marked = !(AX.string(element, "AXMenuItemMarkChar") ?? "").isEmpty
        let submenu = AX.elements(element, kAXChildrenAttribute).first { AX.string($0, kAXRoleAttribute) == "AXMenu" }
        let inside = submenu.map { AX.elements($0, kAXChildrenAttribute).map(signature).joined(separator: "\u{1E}") } ?? ""
        return signature(element) + "\u{1F}" + (marked ? "1" : "0") + "\u{1F}" + inside
    }

    /// Back to just the title and shortcut.
    private nonisolated static func unmarked(_ signature: String) -> String {
        signature.split(separator: "\u{1F}", omittingEmptySubsequences: false).prefix(3).joined(separator: "\u{1F}")
    }

    /// Opens the real menu off screen again and presses the item at `path`.
    private nonisolated static func press(path: [Int], titles: [String], levels: [[String]], in element: AXUIElement, pid: pid_t, screens: [CGRect]) {
        AXUIElementSetMessagingTimeout(element, 0.3)
        let before = windowsOffScreen(of: pid, screens: screens)
        ItemOpener.press(element)
        var menu: AXUIElement?
        for _ in 0..<70 {
            menu = AX.elements(element, kAXChildrenAttribute).first { AX.string($0, kAXRoleAttribute) == "AXMenu" }
            if menu != nil { break }
            usleep(25_000)
        }
        guard let top = menu else {
            log.error("the menu didn't open again")
            return closeLeftovers(of: element, pid: pid, besides: before, screens: screens)
        }
        var current = top
        for (depth, index) in path.enumerated() {
            let items = AX.elements(current, kAXChildrenAttribute)
            let isLast = depth == path.count - 1
            // The menu may have changed since it was copied (an app can
            // reorder its submenus, or list disks that come and go). Take the
            // one item with the title and shortcut it had, if that's unique
            // both now and in the copy (if the one you picked is gone, its twin
            // isn't it). With no title, or twins, only if this menu is exactly
            // as copied. Never a guess.
            let title = depth < titles.count ? titles[depth] : ""
            let copiedMarked = depth < levels.count ? levels[depth] : []
            let copied = copiedMarked.map(unmarked)
            let picked = index < copied.count ? copied[index] : nil
            let nowMarked = items.map(markedSignature)
            let now = nowMarked.map(unmarked)
            let matches = items.indices.filter { now[$0] == picked }
            var found: AXUIElement?
            if !title.isEmpty, let picked, matches.count == 1, copied.filter({ $0 == picked }).count == 1 {
                found = items[matches[0]]
            } else if nowMarked == copiedMarked, index < items.count {
                found = items[index]
            }
            guard let next = found else { break }
            if isLast {
                AXUIElementSetMessagingTimeout(next, 0.5)
                let result = AXUIElementPerformAction(next, kAXPressAction as CFString)
                log.notice("picked a menu item (\(result.rawValue, privacy: .public))")
                if result == .success { return }
                // Turned off since it was copied, say: don't leave the menu open off screen.
                break
            }
            guard let submenu = AX.elements(next, kAXChildrenAttribute).first(where: { AX.string($0, kAXRoleAttribute) == "AXMenu" })
            else { break }
            current = submenu
        }
        // Couldn't find it: close the menu rather than leave it open off screen.
        log.notice("couldn't find the picked menu item; closing the menu")
        _ = AXUIElementPerformAction(top, kAXCancelAction as CFString)
    }
}
