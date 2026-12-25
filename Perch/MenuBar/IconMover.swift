import AppKit
import os

/// A window in the menu bar holding one icon. On macOS 26 Control Center owns
/// them all, whichever app the icon belongs to.
struct BarWindow {
    let id: CGWindowID
    let owner: pid_t
    /// Drawn right now: not hidden, and not in a menu bar that's out of view (full screen).
    let isOnScreen: Bool
    /// Screen coordinates, top-left origin.
    let frame: CGRect

    /// Every icon's window, on screen or pushed off it. Bounds are readable
    /// without Screen Recording.
    static func all() -> [BarWindow] { parse(CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID)) }

    /// Where an icon's window is now, on screen or not.
    static func frame(of id: CGWindowID) -> CGRect? { now(id)?.frame }

    static func now(_ id: CGWindowID) -> BarWindow? {
        var ids = [UnsafeRawPointer(bitPattern: UInt(id))]
        return parse(CGWindowListCreateDescriptionFromArray(CFArrayCreate(nil, &ids, 1, nil))).first
    }

    private static func parse(_ list: CFArray?) -> [BarWindow] {
        guard let windows = list as? [[String: Any]] else { return [] }
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        return windows.compactMap { window in
            guard window[kCGWindowLayer as String] as? Int == statusLevel,
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let owner = window[kCGWindowOwnerPID as String] as? pid_t,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds)
            else { return nil }
            return BarWindow(id: id, owner: owner, isOnScreen: window[kCGWindowIsOnscreen as String] as? Bool ?? false, frame: frame)
        }
    }

    /// The window an icon with this frame is in: Accessibility reports the
    /// icon itself, a little smaller than its window but centered in it.
    static func holding(_ frame: CGRect, among windows: [BarWindow]) -> BarWindow? {
        windows
            // macOS keeps a spare copy of each window at the corner of the screen.
            .filter { $0.frame.origin != .zero && $0.frame.insetBy(dx: -2, dy: -2).contains(CGPoint(x: frame.midX, y: frame.midY)) }
            .min { abs($0.frame.midX - frame.midX) < abs($1.frame.midX - frame.midX) }
            .flatMap { abs($0.frame.midX - frame.midX) <= 8 ? $0 : nil }
    }
}

/// Moves any menu bar icon, the way macOS itself does it: a ⌘-drag.
///
/// The press and the release are addressed to the icon's own window, so nothing
/// under the pointer is clicked. The pointer never moves: both are posted right
/// where it is, and `PointerGuard` gives them their spot on the bar after macOS
/// has placed the pointer.
///
/// It works on hidden icons, and on every app's icons alike. macOS saves the
/// new order itself.
enum IconMover {
    /// One press at a time, on any thread: a click must not land in the middle of a move.
    private static let turn = NSLock()
    private static let log = Logger(subsystem: "com.georgebrothers.perch", category: "move")

    /// Where to drop an icon to land it left of another. Its new neighbors slide left
    /// by its width to make room, and macOS may go by where they were or where they end up.
    enum Aim: String, CaseIterable {
        /// Between the two: right either way, unless the icon is much wider than its neighbors.
        case halfway
        case still
        case slid

        func x(for icon: CGRect, leftOf target: CGRect) -> CGFloat {
            switch self {
            case .halfway: target.minX - icon.width / 2
            case .still: target.minX + 2
            case .slid: target.minX - icon.width + 2
            }
        }
    }

    /// Whether this event is one Perch posted, so its click monitors skip it.
    static func isOwn(_ event: NSEvent) -> Bool {
        let mark = event.cgEvent.flatMap { PointerGuard.Mark(tag: $0.getIntegerValueField(.eventSourceUserData)) }
        return mark == .perch || mark == .click
    }

    /// Drops the icon whose frame is `icon` directly left of the one at
    /// `target`. Call off the main thread; it takes about a tenth of a second.
    /// False if there was nothing to move. The caller checks where it landed.
    static func move(_ icon: CGRect, leftOf target: CGRect, aim: Aim) -> Bool {
        // Before any waiting: by then another icon could be where this one was.
        let windows = BarWindow.all()
        guard let moving = BarWindow.holding(icon, among: windows), moving.frame.width < 2000, // never the divider
              let anchor = BarWindow.holding(target, among: windows), moving.id != anchor.id else {
            log.notice("no window for the icon or its target")
            return false
        }
        turn.lock()
        defer { turn.unlock() }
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
        let isDropped = drag(moving.id, leftOf: anchor.id, aim: aim)
        PointerGuard.shared.end()
        if isDropped { waitUntilStill() }
        return isDropped
    }

    /// The ⌘-drag itself. Your clicks wait until it returns.
    private static func drag(_ icon: CGWindowID, leftOf target: CGWindowID, aim: Aim) -> Bool {
        guard let moving = BarWindow.now(icon), let anchor = BarWindow.now(target),
              isOnBar(anchor, x: aim.x(for: moving.frame, leftOf: anchor.frame)),
              let source = PointerGuard.source(),
              let pointer = CGEvent(source: nil)?.location,
              // Both exist before the press: a press must always get its release.
              let down = event(.leftMouseDown, at: pointer, on: moving, from: source),
              let up = event(.leftMouseUp, at: pointer, on: anchor, from: source) else {
            log.notice("the icon or its target isn't in a menu bar that's showing")
            return false
        }
        down.flags = .maskCommand
        guard PointerGuard.shared.post(down, as: .perch, landingAt: CGPoint(x: moving.frame.midX, y: moving.frame.midY)) != .notPosted else {
            log.error("can't filter mouse events; not moving")
            return false
        }
        // Lifted once its window jumps to the pointer, about 15 ms later. It would
        // show there, so the release follows at once: it's gone within a frame.
        // Never later than 60 ms: from about 100 ms macOS takes it for dragged off the
        // bar, and turns the icon off. Too early does no harm, the icon stays put.
        var lifted = BarWindow.frame(of: moving.id)
        let deadline = Date().addingTimeInterval(0.06)
        while Date() < deadline, let now = lifted, now.origin == moving.frame.origin {
            usleep(300)
            lifted = BarWindow.frame(of: moving.id)
        }

        let x = aim.x(for: moving.frame, leftOf: anchor.frame)
        PointerGuard.shared.deliver(up, as: .perch, landingAt: CGPoint(x: x, y: anchor.frame.midY))
        // Until the menu bar has taken the drop in, a click anywhere would still
        // knock the icon out of the bar. So yours wait a moment longer.
        let droppedAt = Date()
        if lifted?.origin != moving.frame.origin {
            while Date().timeIntervalSince(droppedAt) < 0.15, BarWindow.frame(of: moving.id) == lifted { usleep(2000) }
        }
        usleep(useconds_t(max(0.015, 0.04 - Date().timeIntervalSince(droppedAt)) * 1_000_000))
        return true
    }

    /// Whether a drop at `x`, by this window, lands in a menu bar that's showing.
    /// Anywhere else (a bar that's out of view in full screen or hides
    /// automatically, the middle of a display on the left) turns the icon off.
    private static func isOnBar(_ window: BarWindow, x: CGFloat) -> Bool {
        func isAtTop(_ point: CGPoint) -> Bool? {
            var display = CGDirectDisplayID()
            var count: UInt32 = 0
            CGGetDisplaysWithPoint(point, 1, &display, &count)
            return count > 0 ? abs(CGDisplayBounds(display).minY - window.frame.minY) < 2 : nil
        }
        // Hidden icons are off every screen.
        guard isAtTop(CGPoint(x: x, y: window.frame.midY)) != false else { return false }
        // The window itself may not be drawn: hidden, or no room for it beside the
        // notch. So go by the icons to its right in the same bar.
        return BarWindow.all().contains {
            $0.isOnScreen && $0.frame.width < 2000 && $0.frame.minX >= window.frame.minX && abs($0.frame.minY - window.frame.minY) < 2
                && isAtTop(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) == true
        }
    }

    /// Clicks the icon at the frame `icon` returns, hidden or not, addressed to its
    /// window the same way. The pointer doesn't move. Unlike an Accessibility
    /// press, every app answers it. False if the icon has no window.
    @discardableResult
    static func click(_ icon: () -> CGRect?) -> Bool {
        turn.lock()
        defer { turn.unlock() }
        // Asked for only now: a move may just have shifted it.
        guard let frame = icon(), let window = BarWindow.holding(frame, among: BarWindow.all()),
              let source = PointerGuard.source(),
              let pointer = CGEvent(source: nil)?.location,
              let down = event(.leftMouseDown, at: pointer, on: window, from: source),
              let up = event(.leftMouseUp, at: pointer, on: window, from: source) else { return false }
        for event in [down, up] {
            event.setIntegerValueField(.eventSourceUserData, value: PointerGuard.Mark.click.tag())
        }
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
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(window.owner))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.id))
        event.setIntegerValueField(windowNumber, value: Int64(window.id))
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        return event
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
