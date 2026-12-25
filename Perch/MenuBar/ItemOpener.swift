import AppKit
import ApplicationServices
import os

/// Opens another app's menu bar icon, as if you had clicked it.
@MainActor
enum ItemOpener {
    private static let log = Logger(subsystem: "com.georgebrothers.perch", category: "open")
    /// The latest visit; an older one that's still waiting gives up.
    private static var visit = 0

    /// Clicks the icon where it is, without moving the pointer.
    static func open(_ item: MenuBarItem) {
        let element = item.element
        Task {
            await IconMover.waitForQuietMouse(forRest: false)
            Task.detached(priority: .userInitiated) { press(element) }
        }
    }

    /// One real click. Never a second one to be sure: for some icons a click
    /// is an on/off switch (Background Sounds) or closes what the first opened.
    nonisolated static func press(_ element: AXUIElement) {
        if let frame = AX.frame(of: element), IconMover.click(frame) { return }
        _ = AXUIElementPerformAction(element, kAXPressAction as CFString)
    }

    /// For a hidden icon whose menu can't be copied: it comes into the menu
    /// bar, opens its own menu or panel there, and goes back once that closes.
    static func openInBar(_ item: MenuBarItem, engine: LayoutEngine) async {
        visit += 1
        let current = visit
        guard await engine.bringOut(item) else {
            log.error("couldn't bring \(item.displayName, privacy: .public) out to open it")
            NSSound.beep()
            return
        }
        let before = windows(of: item.pid)
        open(item)
        for _ in 0..<20 where !isShowing(item, besides: before) { try? await Task.sleep(for: .milliseconds(100)) }
        // Twice a second, only while it's open (ten minutes at most).
        var checks = 0
        while current == visit, isShowing(item, besides: before), checks < 1200 {
            checks += 1
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard current == visit else { return }
        engine.putBack()
    }

    /// A menu is open, or a new window of the app's is hanging from the menu bar.
    private static func isShowing(_ item: MenuBarItem, besides before: Set<Int>) -> Bool {
        MenuBarGeometry.isMenuOpen() || !windows(of: item.pid).subtracting(before).isEmpty
    }

    /// The app's windows near the top of a screen, where a menu bar icon's panel opens.
    private static func windows(of pid: pid_t) -> Set<Int> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return [] }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let tops = NSScreen.screens.map { (top: primaryHeight - $0.frame.maxY, frame: $0.frame) }
        return Set(list.compactMap { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let number = window[kCGWindowNumber as String] as? Int,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.height > 40,
                  tops.contains(where: { frame.midX > $0.frame.minX && frame.midX < $0.frame.maxX
                      && frame.minY >= $0.top && frame.minY < $0.top + 80 })
            else { return nil }
            return number
        })
    }
}
