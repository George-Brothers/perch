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
            await IconMover.waitForButtons()
            Task.detached(priority: .userInitiated) { press(element) }
        }
    }

    /// One real click. Never a second one to be sure: for some icons a click
    /// is an on/off switch (Background Sounds) or closes what the first opened.
    nonisolated static func press(_ element: AXUIElement) {
        if IconMover.click({ AX.frame(of: element) }) { return }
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
    private static func isShowing(_ item: MenuBarItem, besides before: Set<CGWindowID>) -> Bool {
        MenuBarGeometry.isMenuOpen() || !windows(of: item.pid).subtracting(before).isEmpty
    }

    /// The app's windows near the top of a screen, where a menu bar icon's panel opens.
    private static func windows(of pid: pid_t) -> Set<CGWindowID> {
        let screens = NSScreen.topDownFrames
        return Set(WindowInfo.visible().filter { window in
            window.owner == pid && window.frame.height > 40 && screens.contains {
                $0.minX < window.frame.midX && window.frame.midX < $0.maxX && (0..<80).contains(window.frame.minY - $0.minY)
            }
        }.map(\.id))
    }
}
