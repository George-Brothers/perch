import CoreGraphics
import Testing

struct PointerGuardTests {
    /// The landing spot travels inside the event, in half points. Displays can
    /// be left of or above the main one, and hidden icons are far off screen.
    @Test(arguments: [CGPoint.zero, CGPoint(x: 1511.5, y: 12), CGPoint(x: -4700, y: 16.5), CGPoint(x: 3000, y: -1440)])
    func marksCarryTheLandingSpot(point: CGPoint) {
        for mark in [PointerGuard.Mark.perch, .replay, .click] {
            let tag = mark.tag(landing: point)
            #expect(PointerGuard.Mark(tag: tag) == mark)
            #expect(PointerGuard.Mark.landing(tag) == point)
        }
    }

    @Test func otherAppsEventsHaveNoMark() {
        #expect(PointerGuard.Mark(tag: 0) == nil)
        #expect(PointerGuard.Mark(tag: 12345) == nil)
    }
}
