import AppKit

/// A window, any app's. macOS lists them without Screen Recording.
struct WindowInfo {
    let id: CGWindowID
    let owner: pid_t
    let ownerName: String
    let layer: Int
    /// Drawn right now: not hidden, and not in a menu bar that's out of view (full screen).
    let isOnScreen: Bool
    /// Screen coordinates, top-left origin.
    let frame: CGRect

    /// Every window on screen, leaving out the desktop's.
    static func visible() -> [WindowInfo] {
        parse(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
    }

    /// Every menu bar icon's window, on screen or pushed off it. On macOS 26
    /// Control Center owns them all, whichever app the icon belongs to.
    static func icons() -> [WindowInfo] {
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        return parse(CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID), layer: statusLevel)
    }

    /// Where a window is now, on screen or not.
    static func frame(of id: CGWindowID) -> CGRect? { now(id)?.frame }

    static func now(_ id: CGWindowID) -> WindowInfo? {
        var ids = [UnsafeRawPointer(bitPattern: UInt(id))]
        return parse(CGWindowListCreateDescriptionFromArray(CFArrayCreate(nil, &ids, 1, nil))).first
    }

    /// The window an icon with this frame is in: Accessibility reports the
    /// icon itself, a little smaller than its window but centered in it.
    static func holding(_ frame: CGRect, among windows: [WindowInfo]) -> WindowInfo? {
        windows
            // macOS keeps a spare copy of each window at the corner of the screen.
            .filter { $0.frame.origin != .zero && $0.frame.insetBy(dx: -2, dy: -2).contains(CGPoint(x: frame.midX, y: frame.midY)) }
            .min { abs($0.frame.midX - frame.midX) < abs($1.frame.midX - frame.midX) }
            .flatMap { abs($0.frame.midX - frame.midX) <= 8 ? $0 : nil }
    }

    private static func parse(_ list: CFArray?, layer wanted: Int? = nil) -> [WindowInfo] {
        (list as? [[CFString: Any]] ?? []).compactMap { window in
            guard let layer = window[kCGWindowLayer] as? Int, wanted == nil || layer == wanted,
                  let id = window[kCGWindowNumber] as? CGWindowID, let owner = window[kCGWindowOwnerPID] as? pid_t,
                  let bounds = window[kCGWindowBounds] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return WindowInfo(id: id, owner: owner, ownerName: window[kCGWindowOwnerName] as? String ?? "", layer: layer,
                              isOnScreen: window[kCGWindowIsOnscreen] as? Bool ?? false, frame: frame)
        }
    }
}

extension NSScreen {
    /// Every screen, with a top-left origin like Accessibility and the window list.
    static var topDownFrames: [CGRect] { screens.map(\.topDownFrame) }

    var topDownFrame: CGRect {
        CGRect(x: frame.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - frame.maxY, width: frame.width, height: frame.height)
    }

    /// A MacBook's own screen.
    var isBuiltIn: Bool {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
        return CGDisplayIsBuiltin(number.uint32Value) != 0
    }
}
