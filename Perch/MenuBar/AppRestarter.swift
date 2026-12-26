import AppKit
import os

/// Restarts Control Center, which draws the menu bar's icons, so it picks up a
/// new icon spacing. It has no windows and macOS starts it again by itself;
/// Apple's icons blink for a moment. Moving icons never needs this (see `IconMover`).
enum AppRestarter {
    /// Kept in Perch's settings: Perch relaunches itself after a spacing change,
    /// and launchd doesn't tell apps when Control Center started.
    private static let lastRestartKey = "lastControlCenterRestart"
    @MainActor private static var lastRestart: Date? {
        get { UserDefaults.standard.object(forKey: lastRestartKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: lastRestartKey) }
    }
    private static let log = Logger(subsystem: "com.georgebrothers.perch", category: "spacing")

    @MainActor static func restartControlCenter() async {
        // launchd waits 10 s before bringing back a process that ran for less
        // than that, leaving the bar without icons; space restarts out.
        func running() -> NSRunningApplication? {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first
        }
        var saidWaiting = false
        while true {
            // A time in the future means the clock changed; don't wait on it.
            // Count from Control Center's own launch too, in case it came back
            // later than the last restart was watched for.
            if let started = [lastRestart, running()?.launchDate].compactMap({ $0 }).max(),
               Date().timeIntervalSince(started) >= 0,
               Date().timeIntervalSince(started) < 10.5 {
                try? await Task.sleep(for: .seconds(10.5 - Date().timeIntervalSince(started)))
                continue
            }
            // That wait can be long; don't restart while the screen is
            // locked (wait for the unlock, which can be overnight), or close
            // a menu you opened meanwhile (menus close soon; check twice a second).
            if screenIsLocked {
                log.notice("restart waiting for the screen to unlock")
                await waitForUnlock()
                continue
            }
            if MenuBarGeometry.isMenuOpen() {
                if !saidWaiting { log.notice("restart waiting: a menu is open") }
                saidWaiting = true
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            break
        }
        guard let app = running() else { return }
        lastRestart = Date()
        kill(app.processIdentifier, SIGTERM)
        // Gone, then back with its icons drawn.
        for _ in 0..<60 where !app.isTerminated { try? await Task.sleep(for: .milliseconds(50)) }
        for _ in 0..<240 {
            if let next = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first,
               next.processIdentifier != app.processIdentifier, next.isFinishedLaunching {
                // launchd counts its 10 s from the new launch, so the spacing does too.
                lastRestart = Date()
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// Waits for the screen to unlock; returns at once if it isn't locked.
    static func waitForUnlock() async {
        // Listen before looking, so an unlock in between isn't missed. A slow
        // check once a minute covers a notice that never comes.
        let center = DistributedNotificationCenter.default()
        let wakes = AsyncStream<Void> { continuation in
            let observer = center.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil,
                                              queue: nil) { _ in continuation.yield() }
            let ticker = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                    continuation.yield()
                }
            }
            continuation.onTermination = { _ in
                center.removeObserver(observer)
                ticker.cancel()
            }
        }
        guard screenIsLocked else { return }
        for await _ in wakes {
            // The lock flag can lag the notice by a moment.
            for _ in 0..<6 where screenIsLocked {
                try? await Task.sleep(for: .milliseconds(500))
            }
            if !screenIsLocked { return }
        }
    }

    /// Whether the login window is covering the screen.
    static var screenIsLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}
