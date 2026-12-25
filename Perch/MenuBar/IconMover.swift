import AppKit
import os

/// A window in the menu bar holding one icon. On macOS 26 Control Center owns
/// them all, whichever app the icon belongs to.
struct BarWindow {
    let id: CGWindowID
    let owner: pid_t
    /// Screen coordinates, top-left origin.
    let frame: CGRect

    /// Every icon's window, on screen or pushed off it. Bounds are readable
    /// without Screen Recording.
    static func all() -> [BarWindow] {
        guard let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        return windows.compactMap { window in
            guard window[kCGWindowLayer as String] as? Int == statusLevel,
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let owner = window[kCGWindowOwnerPID as String] as? pid_t,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds)
            else { return nil }
            return BarWindow(id: id, owner: owner, frame: frame)
        }
    }

    /// The window an icon with this frame is in: Accessibility reports the
    /// icon itself, a little smaller than its window but centered in it.
    static func holding(_ frame: CGRect, among windows: [BarWindow]) -> BarWindow? {
        windows
            .filter { $0.frame.insetBy(dx: -2, dy: -2).contains(CGPoint(x: frame.midX, y: frame.midY)) }
            .min { abs($0.frame.midX - frame.midX) < abs($1.frame.midX - frame.midX) }
            .flatMap { abs($0.frame.midX - frame.midX) <= 8 ? $0 : nil }
    }
}

/// Moves any menu bar icon, the way macOS itself does it: a ⌘-drag.
///
/// The press and the release are addressed to the icon's own window, so nothing
/// under the pointer is clicked. The pointer never moves: both are posted right
/// where it is, and `PointerGuard` gives the release the icon's new spot after
/// macOS has placed the pointer.
///
/// It works on hidden icons, and on every app's icons alike. macOS saves the
/// new order itself.
enum IconMover {
    /// Marks Perch's own events, so its click monitors skip them.
    static let eventTag: Int64 = 0x5045_5243 // "PERC"
    private static let log = Logger(subsystem: "com.georgebrothers.perch", category: "move")

    /// Different ways to aim, tried in turn when an icon doesn't land.
    enum Aim: Int, CaseIterable {
        /// By where the target is once the icon has been lifted out of the bar.
        case afterLift
        /// By where it was before.
        case beforeLift
        /// Press on the bar itself, not at the pointer.
        case onBar
    }

    /// Whether this event is one Perch posted.
    static func isOwn(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == eventTag
    }

    /// Drops the icon whose frame is `icon` directly left of the one at
    /// `target`. Call off the main thread; it takes about a tenth of a second.
    /// False if there was nothing to move. The caller checks where it landed.
    static func move(_ icon: CGRect, leftOf target: CGRect, aim: Aim) -> Bool {
        let windows = BarWindow.all()
        guard let moving = BarWindow.holding(icon, among: windows),
              let anchor = BarWindow.holding(target, among: windows), moving.id != anchor.id,
              let source = CGEventSource(stateID: .hidSystemState),
              let pointer = CGEvent(source: nil)?.location,
              // Both exist before the press: a press must always get its release.
              let down = event(.leftMouseDown, at: pointer, on: moving, from: source),
              let up = event(.leftMouseUp, at: pointer, on: anchor, from: source) else {
            log.notice("no window for the icon or its target")
            return false
        }
        // By default macOS ignores the real mouse for a moment after a posted event.
        source.localEventsSuppressionInterval = 0
        for state in [CGEventSuppressionState.eventSuppressionStateRemoteMouseDrag, .eventSuppressionStateSuppressionInterval] {
            source.setLocalEventsFilterDuringSuppressionState(
                [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents], state: state)
        }
        down.flags = .maskCommand
        // A click of yours may just have started: let it finish.
        var tries = 0
        while !PointerGuard.shared.begin() {
            tries += 1
            guard tries < 50 else {
                log.error("can't filter mouse events; not moving")
                return false
            }
            usleep(20_000)
        }

        let press = aim == .onBar ? CGPoint(x: anchor.frame.maxX - 1, y: anchor.frame.midY) : pointer
        PointerGuard.shared.post(down, landingAt: press)
        // Lifted once its window follows the pointer; usually 25 to 50 ms.
        let deadline = Date().addingTimeInterval(0.25)
        while Date() < deadline, let now = frame(of: moving.id), now.minX == moving.frame.minX { usleep(2000) }

        // The icon's left edge goes a hair past the target's: macOS then puts it just left of the target.
        var edge = anchor.frame.minX
        if aim != .beforeLift, let lifted = frame(of: anchor.id),
           // Lifting shifts neighbors by the icon's width at most; more is a layout still in motion.
           abs(lifted.minX - edge) <= moving.frame.width + 4 { edge = lifted.minX }
        let released = PointerGuard.shared.post(up, landingAt: CGPoint(x: edge + 2, y: anchor.frame.midY))
        // Until the menu bar has taken the drop in, a click anywhere would still
        // knock the icon out of the bar. So yours wait a moment longer.
        let droppedAt = Date()
        let held = frame(of: moving.id)
        while Date().timeIntervalSince(droppedAt) < 0.15, frame(of: moving.id) == held { usleep(2000) }
        usleep(useconds_t(max(0.015, 0.04 - Date().timeIntervalSince(droppedAt)) * 1_000_000))
        PointerGuard.shared.end()
        if !released { log.error("the release didn't go through the filter") }
        waitUntilStill()
        return true
    }

    /// Clicks the icon whose frame is `icon`, hidden or not, addressed to its
    /// window the same way. The pointer doesn't move. Unlike an Accessibility
    /// press, every app answers it. False if the icon has no window.
    @discardableResult
    static func click(_ icon: CGRect) -> Bool {
        guard let window = BarWindow.holding(icon, among: BarWindow.all()),
              let source = CGEventSource(stateID: .hidSystemState),
              let pointer = CGEvent(source: nil)?.location,
              let down = event(.leftMouseDown, at: pointer, on: window, from: source),
              let up = event(.leftMouseUp, at: pointer, on: window, from: source) else { return false }
        source.localEventsSuppressionInterval = 0
        down.post(tap: .cgSessionEventTap)
        usleep(15_000)
        // The hand may have moved meanwhile, and the pointer goes where the event is.
        up.location = CGEvent(source: nil)?.location ?? pointer
        up.post(tap: .cgSessionEventTap)
        return true
    }

    private static func event(_ type: CGEventType, at point: CGPoint, on window: BarWindow, from source: CGEventSource) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left),
              // The window number; Core Graphics has no public name for this field.
              let windowNumber = CGEventField(rawValue: 0x33) else { return nil }
        event.flags = []
        event.setIntegerValueField(.eventSourceUserData, value: eventTag)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(window.owner))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.id))
        event.setIntegerValueField(windowNumber, value: Int64(window.id))
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        return event
    }

    private static func frame(of id: CGWindowID) -> CGRect? {
        BarWindow.all().first { $0.id == id }?.frame
    }

    /// Waits until the bar stops shifting (0.8 s at most).
    static func waitUntilStill() {
        var last: [CGRect] = []
        var still = 0
        for _ in 0..<40 {
            usleep(20_000)
            let now = BarWindow.all().map(\.frame)
            still = now == last ? still + 1 : 0
            if still >= 3 { return }
            last = now
        }
    }

    /// Waits until no mouse button is down: you're in the middle of something.
    static func waitForButtons() async {
        while PointerGuard.isButtonDown { try? await Task.sleep(for: .milliseconds(20)) }
    }
}
