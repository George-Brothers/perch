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
///   it early, wherever the pointer is, and macOS takes an icon dropped away
///   from the bar out of it),
/// - pointer movement stays plain movement instead of dragging the icon.
///
/// The filter is off except during a move.
final class PointerGuard: @unchecked Sendable {
    static let shared = PointerGuard()

    /// Marks your own clicks when they're sent on, late.
    private static let replayTag: Int64 = 0x5045_5250 // "PERP"

    private let lock = NSLock()
    private let passed = DispatchSemaphore(value: 0)
    private var tap: CFMachPort?
    private var isHolding = false
    /// Where the next events Perch posts should appear to be, in order.
    private var landings: [CGPoint] = []
    /// Your clicks, waiting for the icon to be dropped.
    private var held: [CGEvent] = []

    /// Starts filtering. False if macOS won't let Perch filter events (no
    /// Accessibility access): then nothing may be moved.
    func begin() -> Bool {
        guard let tap = lock.withLock({ self.tap }) ?? makeTap() else { return false }
        while passed.wait(timeout: .now()) == .success {}
        lock.withLock {
            landings = []
            held = []
            isHolding = true
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        // A button that went down just before the filter was on is yours to finish.
        let startedLate = Self.isButtonDown && lock.withLock { held.isEmpty }
        if CGEvent.tapIsEnabled(tap: tap), !startedLate { return true }
        end()
        return false
    }

    /// Whether you're holding a mouse button down.
    static var isButtonDown: Bool {
        [CGMouseButton.left, .right, .center].contains { CGEventSource.buttonState(.hidSystemState, button: $0) }
    }

    /// Posts an event at the pointer that the menu bar sees at `point`.
    /// Returns once it's through the filter; false if that didn't happen.
    @discardableResult
    func post(_ event: CGEvent, landingAt point: CGPoint) -> Bool {
        // Unfiltered, the release would drop the icon wherever the pointer is.
        if let tap = lock.withLock({ self.tap }), !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
        lock.withLock { landings.append(point) }
        event.location = CGEvent(source: nil)?.location ?? event.location
        event.post(tap: .cgSessionEventTap)
        return passed.wait(timeout: .now() + 0.1) == .success
    }

    /// Sends your waiting clicks on and stops filtering.
    func end() {
        while true {
            let next: CGEvent? = lock.withLock {
                if held.isEmpty { isHolding = false; return nil }
                return held.removeFirst()
            }
            guard let next else { break }
            guard let replay = Self.replay(of: next) else { continue }
            if !post(replay, landingAt: next.location) {
                // Filtering isn't working; the rest go straight on, never around in circles.
                lock.withLock { isHolding = false }
            }
        }
        if let tap = lock.withLock({ self.tap }) { CGEvent.tapEnable(tap: tap, enable: false) }
    }

    /// A new event just like yours: one that came through the filter can't be posted again with a mark on it.
    private static func replay(of event: CGEvent) -> CGEvent? {
        let button = CGMouseButton(rawValue: UInt32(event.getIntegerValueField(.mouseEventButtonNumber))) ?? .left
        guard let source = CGEventSource(stateID: .hidSystemState),
              let copy = CGEvent(mouseEventSource: source, mouseType: event.type,
                                 mouseCursorPosition: event.location, mouseButton: button) else { return nil }
        source.localEventsSuppressionInterval = 0
        copy.flags = event.flags
        for field in [CGEventField.mouseEventButtonNumber, .mouseEventClickState, .mouseEventNumber] {
            copy.setIntegerValueField(field, value: event.getIntegerValueField(field))
        }
        copy.setDoubleValueField(.mouseEventPressure, value: event.getDoubleValueField(.mouseEventPressure))
        copy.setIntegerValueField(.eventSourceUserData, value: replayTag)
        return copy
    }

    // MARK: - The filter

    private func makeTap() -> CFMachPort? {
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                    .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            return Unmanaged<PointerGuard>.fromOpaque(info).takeUnretainedValue().filter(type, event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return nil }
        CGEvent.tapEnable(tap: tap, enable: false)
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "Perch pointer guard"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        lock.withLock { self.tap = tap }
        return tap
    }

    private func filter(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = lock.withLock({ isHolding ? self.tap : nil }) { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let tag = event.getIntegerValueField(.eventSourceUserData)
        if tag == IconMover.eventTag || tag == Self.replayTag {
            lock.withLock { if !landings.isEmpty { event.location = landings.removeFirst() } }
            if tag == Self.replayTag { event.setIntegerValueField(.eventSourceUserData, value: 0) }
            passed.signal()
            return Unmanaged.passUnretained(event)
        }
        if type == .leftMouseDragged {
            event.type = .mouseMoved
            return Unmanaged.passUnretained(event)
        }
        let isHeld = lock.withLock {
            guard isHolding, let copy = event.copy() else { return false }
            held.append(copy)
            return true
        }
        return isHeld ? nil : Unmanaged.passUnretained(event)
    }
}
