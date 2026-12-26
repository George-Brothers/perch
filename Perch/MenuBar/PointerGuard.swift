import CoreGraphics
import Foundation

/// Keeps your mouse yours for the few hundredths of a second Perch holds an icon.
///
/// macOS puts the pointer wherever a posted mouse event says it is, so Perch
/// posts its events right where the pointer already is. This filter, further
/// along, changes their location to the one the menu bar should see.
///
/// Your own mouse goes through it too while an icon is held:
/// - a click waits until the icon is dropped (your button coming up would drop
///   it early, wherever the pointer is, and macOS turns off an icon that's
///   dropped away from the bar),
/// - a drag waits with its click; until then the pointer just moves.
///
/// The filter is off except during a move. One move at a time (see `IconMover`).
final class PointerGuard: @unchecked Sendable {
    static let shared = PointerGuard()

    private let lock = NSLock()
    private let passed = DispatchSemaphore(value: 0)
    private var tap: CFMachPort?
    private var isHolding = false
    /// Your clicks, waiting for the icon to be dropped.
    private var held: [CGEvent] = []

    /// Whether you're holding a mouse button down (side buttons too).
    static var isButtonDown: Bool {
        (0..<5).compactMap(CGMouseButton.init).contains { CGEventSource.buttonState(.hidSystemState, button: $0) }
    }

    /// Starts filtering. False if a button is already down, or macOS won't let
    /// Perch filter events (no Accessibility access): then nothing may be moved.
    func begin() -> Bool {
        guard !Self.isButtonDown, let tap = tap ?? makeTap() else { return false }
        lock.withLock { isHolding = true }
        CGEvent.tapEnable(tap: tap, enable: true)
        // A button that went down just before the filter was on is yours to finish.
        let startedLate = Self.isButtonDown && lock.withLock { held.isEmpty }
        let isOn = CGEvent.tapIsEnabled(tap: tap)
        if isOn, !startedLate { return true }
        end()
        if !isOn {
            // Accessibility was turned off and on again, say: start with a new one next time.
            CFMachPortInvalidate(tap)
            self.tap = nil
        }
        return false
    }

    /// `late`: posted, but not seen coming through the filter in time.
    enum Outcome { case passed, late, notPosted }

    /// Posts an event at the pointer that the menu bar sees at `point`, and
    /// waits until it's through the filter.
    func post(_ event: CGEvent, as mark: Mark, landingAt point: CGPoint) -> Outcome {
        guard let tap else { return .notPosted }
        event.setIntegerValueField(.eventSourceUserData, value: mark.tag(landing: point))
        // macOS turns a filter off when the Mac is very busy.
        CGEvent.tapEnable(tap: tap, enable: true)
        guard CGEvent.tapIsEnabled(tap: tap), let pointer = CGEvent(source: nil)?.location else { return .notPosted }
        while passed.wait(timeout: .now()) == .success {}
        event.location = pointer
        event.post(tap: .cgSessionEventTap)
        // A click of yours needs the filter to put it in its place, so it gets
        // longer. An icon in the air can't wait.
        return passed.wait(timeout: .now() + (mark == .replay ? 0.5 : 0.1)) == .success ? .passed : .late
    }

    /// Posts an event that has to arrive at `point`: the one that drops an
    /// icon, or a click of yours. If the filter fails, the pointer goes there
    /// and back instead; dropping the icon where the pointer is would lose it.
    func deliver(_ event: CGEvent, as mark: Mark, landingAt point: CGPoint) {
        let outcome = post(event, as: mark, landingAt: point)
        // A click of yours that's only late must not arrive twice. A second release does no harm.
        if outcome == .passed || outcome == .late && mark == .replay { return }
        let pointer = CGEvent(source: nil)?.location ?? point
        event.location = point
        event.post(tap: .cgSessionEventTap)
        CGWarpMouseCursorPosition(pointer)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Sends your waiting clicks on and stops filtering.
    func end() {
        while true {
            let next: CGEvent? = lock.withLock {
                if held.isEmpty { isHolding = false; return nil }
                return held.removeFirst()
            }
            guard let next else { break }
            if let replay = Self.replay(of: next) { deliver(replay, as: .replay, landingAt: next.location) }
        }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
    }

    /// Where Perch's events come from. By default macOS ignores the real mouse
    /// for a moment after a posted event, and while a posted press is down.
    static func source() -> CGEventSource? {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0
        for state in [CGEventSuppressionState.eventSuppressionStateRemoteMouseDrag, .eventSuppressionStateSuppressionInterval] {
            source?.setLocalEventsFilterDuringSuppressionState(
                [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents], state: state)
        }
        return source
    }

    /// A new event just like yours: one that came through the filter loses its mark when it's posted again.
    private static func replay(of event: CGEvent) -> CGEvent? {
        let button = CGMouseButton(rawValue: UInt32(event.getIntegerValueField(.mouseEventButtonNumber))) ?? .left
        guard let source = source(),
              let copy = CGEvent(mouseEventSource: source, mouseType: event.type,
                                 mouseCursorPosition: event.location, mouseButton: button) else { return nil }
        copy.flags = event.flags
        for field in [CGEventField.mouseEventButtonNumber, .mouseEventClickState, .mouseEventNumber, .mouseEventSubtype] {
            copy.setIntegerValueField(field, value: event.getIntegerValueField(field))
        }
        copy.setDoubleValueField(.mouseEventPressure, value: event.getDoubleValueField(.mouseEventPressure))
        return copy
    }

    // MARK: - Marks

    /// Who an event Perch posts is from. The mark and the landing spot travel
    /// in the event itself, so no two events can mix up their spots. macOS
    /// takes an event's mark only once; setting it again does nothing.
    enum Mark: Int64 {
        /// Perch's own press or release.
        case perch = 0x5045
        /// Your click, sent on late.
        case replay = 0x5052
        /// Perch's click on an icon, outside a move. The filter leaves it alone.
        case click = 0x5043

        /// 16 bits of mark, then x and y in half points.
        func tag(landing point: CGPoint = .zero) -> Int64 {
            func pack(_ value: CGFloat) -> Int64 { Int64((value * 2).rounded()) & 0xFF_FFFF }
            return rawValue << 48 | pack(point.x) << 24 | pack(point.y)
        }

        init?(tag: Int64) { self.init(rawValue: tag >> 48) }

        static func landing(_ tag: Int64) -> CGPoint {
            // Shifted up and back down, to keep the sign.
            func unpack(_ value: Int64) -> CGFloat { CGFloat((value << 40) >> 40) / 2 }
            return CGPoint(x: unpack(tag >> 24), y: unpack(tag))
        }
    }

    // MARK: - The filter

    /// How a drag with each button is reported.
    private static let drag: [CGEventType: CGEventType] = [
        .leftMouseDown: .leftMouseDragged, .leftMouseDragged: .leftMouseDragged,
        .rightMouseDown: .rightMouseDragged, .rightMouseDragged: .rightMouseDragged,
        .otherMouseDown: .otherMouseDragged, .otherMouseDragged: .otherMouseDragged,
    ]

    private func makeTap() -> CFMachPort? {
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                    .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                                    .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            return Unmanaged<PointerGuard>.fromOpaque(info).takeUnretainedValue().filter(type, event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: types.reduce(0) { $0 | 1 << $1.rawValue }, callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return nil }
        CGEvent.tapEnable(tap: tap, enable: false)
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            CFRunLoopRun()
        }
        thread.name = "Perch pointer guard"
        thread.qualityOfService = .userInteractive
        thread.start()
        self.tap = tap
        return tap
    }

    private func filter(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let unchanged = Unmanaged.passUnretained(event)
        // macOS turned the filter off, as it does when the Mac is very busy: back on if it's needed.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap, lock.withLock({ isHolding }) { CGEvent.tapEnable(tap: tap, enable: true) }
            return unchanged
        }
        let tag = event.getIntegerValueField(.eventSourceUserData)
        if let mark = Mark(tag: tag) {
            if mark == .click { return unchanged }
            event.location = Mark.landing(tag)
            passed.signal()
            return unchanged
        }
        return lock.withLock {
            guard isHolding else { return unchanged }
            guard let copy = event.copy() else { return unchanged }
            guard Self.drag[type] == type else {
                held.append(copy)
                return nil
            }
            // With a waiting press it's a drag of yours: its last spot goes along with your click.
            if let last = held.last, let yours = Self.drag[last.type] {
                if last.type == yours { held.removeLast() }
                copy.type = yours
                held.append(copy)
            }
            event.type = .mouseMoved
            return unchanged
        }
    }
}
