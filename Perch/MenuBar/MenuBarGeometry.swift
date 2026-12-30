import AppKit

/// Cheap, on-demand questions about the menu bar. Nothing here runs on a timer.
enum MenuBarGeometry {
    /// Whether an icon's frame (top-down from the main screen, as Accessibility
    /// gives it) is in this screen's menu bar, including one auto-hidden above
    /// it. Checks both directions, so a display stacked above or below doesn't count.
    static func isInMenuBar(_ frame: CGRect, of screen: NSScreen) -> Bool {
        let top = screen.topDownFrame.minY
        return screen.frame.minX <= frame.minX && frame.minX < screen.frame.maxX
            && frame.minY > top - 60 && frame.minY < top + menuBarHeight(for: screen) + 4
    }

    static func menuBarHeight(for screen: NSScreen) -> CGFloat {
        max(
            NSStatusBar.system.thickness,
            screen.frame.maxY - screen.visibleFrame.maxY,
            screen.safeAreaInsets.top
        )
    }

    /// Whether a point in screen coordinates is inside some display's menu bar.
    static func isInMenuBar(_ point: NSPoint) -> Bool {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) else {
            return false
        }
        return point.y >= screen.frame.maxY - menuBarHeight(for: screen)
    }

    /// Whether a point (screen coordinates, bottom-left origin) is empty menu
    /// bar space: in the bar, but not on an app menu or any icon. Without
    /// Accessibility, the answer is no.
    @MainActor static func isEmptyMenuBarSpace(_ point: NSPoint) -> Bool {
        guard isInMenuBar(point), AXIsProcessTrusted(),
              let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }),
              // Not the front app: while Perch's own window is in front, the
              // menu bar still belongs to the app before it.
              let front = (NSWorkspace.shared.menuBarOwningApplication
                  ?? NSWorkspace.shared.frontmostApplication)?.processIdentifier else { return false }
        let spot = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y)
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        let icons = WindowInfo.visible().filter { $0.layer == statusLevel && $0.frame.width < 2000 }
        if icons.contains(where: { $0.frame.contains(spot) }) { return false }
        // No clock up there: the bar is out of view, and this is the top of a full-screen app.
        let bar = screen.topDownFrame
        guard icons.contains(where: { abs($0.frame.minY - bar.minY) < 1 && bar.minX <= $0.frame.midX && $0.frame.midX < bar.maxX }) else { return false }
        // Known ahead, so nothing has to be asked now. (Another display's menu bar can be another app's.)
        let menus = menuWidths[front], distance = spot.x - screen.frame.minX
        if let menus, menus.screenLeft == screen.frame.minX { return distance >= menus.width }

        var element: AXUIElement?
        // A busy app must not hold up the click.
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.1)
        defer { AXUIElementSetMessagingTimeout(systemWide, 0) } // it's for all of Perch
        let error = AXUIElementCopyElementAtPosition(systemWide, Float(spot.x), Float(spot.y), &element)
        // T3 Code, for one, doesn't answer for over a second after a click up here.
        // Its menus open within 0.1 s, so nothing there by now means empty space.
        if error == .cannotComplete { return distance >= menus?.width ?? 0 && !isMenuOpen() }
        guard error == .success, let element else { return false }
        var role: CFTypeRef?
        var pid: pid_t = 0
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        AXUIElementGetPid(element, &pid)
        return role as? String == kAXMenuBarRole as String && pid == front
    }

    /// How far each app's menus reach into the menu bar, and on which screen.
    @MainActor private static var menuWidths: [pid_t: (screenLeft: CGFloat, width: CGFloat)] = [:]

    /// Around a notch, they reach further.
    @MainActor static func forgetMenus() { menuWidths = [:] }

    /// Asks an app where its menus end, for the next click up there.
    @MainActor static func learnMenus(of app: pid_t) {
        Task.detached {
            let element = AXUIElementCreateApplication(app)
            AXUIElementSetMessagingTimeout(element, 2)
            guard let bar = AX.element(element, kAXMenuBarAttribute), let left = AX.frame(of: bar)?.minX,
                  let right = AX.elements(bar, kAXChildrenAttribute).compactMap(AX.frame).map(\.maxX).max(), right > left else { return }
            await MainActor.run { menuWidths[app] = (left, right - left) }
        }
    }

    /// Owners whose always-present windows hang from the top of the screen
    /// but are not menus.
    private static let ignoredOwners: Set<String> = ["Window Server", "Dock", "Notification Center"]

    /// Perch's own panels (drawer, Arrange) sit at menu level but aren't menus.
    @MainActor static var ignoredWindowNumbers: Set<Int> = []

    /// Processes with an icon in the menu bar, as of the last scan. Nil: none yet.
    @MainActor static var iconOwners: Set<pid_t>?

    /// Whether any app has a menu or menu bar panel open right now.
    /// Reads window levels and sizes only, so it needs no Screen Recording permission.
    ///
    /// Three shapes count as an open menu:
    /// - a regular menu (pop-up menu level),
    /// - a Control Center panel such as Wi-Fi or Bluetooth (macOS 26 shows these
    ///   one level below the menu bar, starting at the top of the screen),
    /// - a popover hanging from a menu bar icon. One that's no higher than a
    ///   window kept on top counts only if its app has an icon up there: else
    ///   it's a window you put against the menu bar.
    /// Overlay windows above level 1000 (dictation pills and the like) are ignored.
    @MainActor static func isMenuOpen(besidesPerchs: Bool = false) -> Bool {
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let floatingLevel = Int(CGWindowLevelForKey(.floatingWindow))
        let bars = NSScreen.screens.map { (frame: $0.topDownFrame, height: menuBarHeight(for: $0)) }
        return WindowInfo.visible().contains { window in
            // Perch's own panels sit at menu level but aren't menus.
            if ignoredWindowNumbers.contains(Int(window.id)) || besidesPerchs && window.owner == getpid() { return false }
            if window.layer == menuLevel { return true }
            guard (1..<1000).contains(window.layer), !window.ownerName.isEmpty, !ignoredOwners.contains(window.ownerName),
                  window.layer > floatingLevel || iconOwners?.contains(window.owner) ?? true,
                  // Menu bar icons themselves are exactly bar-height. Anything taller
                  // that starts at or just under the menu bar is a panel hanging from it.
                  let bar = bars.first(where: { $0.frame.contains(CGPoint(x: window.frame.midX, y: window.frame.minY)) })
            else { return false }
            return window.frame.minY <= bar.frame.minY + bar.height + 4 && window.frame.height > bar.height + 4
        }
    }
}
