import CoreGraphics

/// Works out which window in the menu bar each icon is in.
///
/// Accessibility says where an icon is, and the window there is the icon's. But
/// an app can go on reporting an old spot for its hidden icon long after the bar
/// has slid, and by then another icon's window may be there. A window keeps its
/// number wherever it goes, so once an icon's window is known, that settles it.
enum WindowMatch {
    struct Icon {
        /// Where Accessibility says it is.
        let frame: CGRect
        /// The window it was in at the last scan.
        var known: CGWindowID?
        /// It had no window at the last scan: turned off in System Settings.
        var wasOff = false
    }

    /// The window of each icon, nil for ones that have none. `isSure` is false if
    /// a new icon's window couldn't be told: the bar may still be sliding.
    static func windows(for icons: [Icon], among windows: [WindowInfo]) -> (found: [WindowInfo?], isSure: Bool) {
        let seen = icons.map { WindowInfo.holding($0.frame, among: windows) }
        let claims = Dictionary(seen.compactMap { $0?.id }.map { ($0, 1) }, uniquingKeysWith: +)
        let live = Dictionary(windows.map { ($0.id, $0) }) { a, _ in a }
        var known = icons.map { $0.known.flatMap { live[$0] } }

        // Every icon in a window of its own: nothing is out of date.
        let isWhole = claims.values.allSatisfy { $0 == 1 } && zip(icons, seen).allSatisfy { $1 != nil || $0.wasOff }
        if isWhole { return (seen, true) }

        // Every display has its own copies of the windows. If most icons are in
        // ones never seen before, the menu bar is on another display now.
        let before = Set(known.compactMap { $0?.id })
        if claims.keys.filter({ !before.contains($0) }).count * 2 > claims.count { known = known.map { _ in nil } }

        let taken = Set(known.compactMap { $0?.id })
        var isSure = true
        let found = icons.indices.map { index -> WindowInfo? in
            if let window = known[index] { return window }
            if let window = seen[index], !taken.contains(window.id), claims[window.id] == 1 { return window }
            if !icons[index].wasOff { isSure = false }
            return nil
        }
        return (found, isSure)
    }
}
