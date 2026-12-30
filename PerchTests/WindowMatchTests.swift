import CoreGraphics
import Testing

/// Which window each icon is in. Three 40 pt windows, numbered 1 to 3.
struct WindowMatchTests {
    private typealias Icon = WindowMatch.Icon

    private func window(_ id: CGWindowID, at x: CGFloat) -> WindowInfo {
        WindowInfo(id: id, owner: 1, ownerName: "Control Center", layer: 25, isOnScreen: true,
                   frame: CGRect(x: x, y: 0, width: 40, height: 33))
    }

    /// Where Accessibility puts the icon in a window at `x`: centered, and a little smaller.
    private func icon(_ x: CGFloat, known: CGWindowID? = nil, wasOff: Bool = false) -> Icon {
        Icon(frame: CGRect(x: x + 8, y: 4, width: 24, height: 24), known: known, wasOff: wasOff)
    }

    private var bar: [WindowInfo] { [window(1, at: 140), window(2, at: 180), window(3, at: 220)] }

    private func ids(_ icons: [Icon], among windows: [WindowInfo]) -> [CGWindowID?] {
        WindowMatch.windows(for: icons, among: windows).found.map { $0?.id }
    }

    @Test func newIconsGoByWhereTheyAre() {
        #expect(ids([icon(140), icon(180), icon(220)], among: bar) == [1, 2, 3])
    }

    /// The bar slid 40 pt, and icon 2 still reports its old spot, where icon 1 is now.
    @Test func anOldSpotDoesntHideAnIcon() {
        let icons = [icon(140, known: 1), icon(140, known: 2), icon(220, known: 3)]
        #expect(ids(icons, among: bar) == [1, 2, 3])
        #expect(WindowMatch.windows(for: icons, among: bar).isSure)
    }

    @Test func aSpotWithNoWindowDoesntHideAnIcon() {
        #expect(ids([icon(900, known: 1), icon(180, known: 2), icon(220, known: 3)], among: bar) == [1, 2, 3])
    }

    @Test func twoNewIconsInOneSpotAreNeverGuessed() {
        let icons = [icon(140), icon(140), icon(220)]
        #expect(ids(icons, among: bar) == [nil, nil, 3])
        #expect(!WindowMatch.windows(for: icons, among: bar).isSure)
    }

    @Test func anIconTurnedOffHasNoWindow() {
        let icons = [icon(900, wasOff: true), icon(140, known: 1), icon(180, known: 2)]
        #expect(ids(icons, among: bar) == [nil, 1, 2])
        #expect(WindowMatch.windows(for: icons, among: bar).isSure)
    }

    /// Every display has its own windows with their own numbers.
    @Test func movingToAnotherDisplayForgetsTheOldWindows() {
        let both = bar + [window(11, at: 2140), window(12, at: 2180), window(13, at: 2220)]
        #expect(ids([icon(2140, known: 1), icon(2180, known: 2), icon(2220, known: 3)], among: both) == [11, 12, 13])
        #expect(ids([icon(2140, known: 1), icon(2180, known: 2), icon(2180, known: 3)], among: both) == [11, nil, nil])
    }
}
