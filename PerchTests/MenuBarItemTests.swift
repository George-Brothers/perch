import ApplicationServices
import Testing

struct MenuBarItemTests {
    private func item(_ baseID: String, pid: pid_t = 1, id: String? = nil, identifier: String? = nil) -> MenuBarItem {
        MenuBarItem(id: id ?? baseID, baseID: baseID, element: AXUIElementCreateSystemWide(), pid: pid, bundleID: nil,
                    appName: "App", identifier: identifier, label: nil, frame: .zero)
    }

    /// Three processes share a bundle ID. The first kept its number from the last
    /// scan, when another was before it.
    @Test func sharedNamesGetANumberEach() {
        let items = MenuBarScanner.numbered([item("p#0", pid: 30), item("p#0", pid: 20), item("p#0", pid: 10, id: "p#0#app2"), item("q#0", pid: 5)])
        #expect(items.map(\.id) == ["q#0", "p#0", "p#0#app2", "p#0#app3"])
    }

    @Test func onlyProcessNumbersAreThrownAway() {
        #expect(MenuBarItem.isProcessNumber("3534#0"))
        for key in ["com.example.app#0", "1Password#0", "3534", ""] { #expect(!MenuBarItem.isProcessNumber(key)) }
    }

    @Test func aStatusOnLaterLinesIsntPartOfTheName() {
        #expect(MenuBarItem.stable("OneDrive — Personal\nBacked up and synced") == "OneDrive — Personal")
        #expect(MenuBarItem.stable("Plain") == "Plain")
    }

    @Test func macOSPlacesTheseItself() {
        for name in ["com.apple.menuextra.clock", "com.apple.menuextra.controlcenter", "com.apple.menuextra.audiovideo", "com.example.app.liveActivity"] {
            #expect(!item("x", identifier: name).isMovable)
        }
        #expect(item("x", identifier: "com.apple.menuextra.wifi").isMovable)
        #expect(item("x").isMovable)
    }
}
