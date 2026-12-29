import AppKit
import ApplicationServices

/// Lists every app's menu bar icons through the Accessibility API.
///
/// On macOS 26 every menu bar icon's window belongs to Control Center, so the
/// window list can't say which app owns which icon. Accessibility can: each
/// app exposes its icons as children of its "extras menu bar".
/// Runs only when asked (a pass, or Arrange or Perch's bar opening), never on a timer.
enum MenuBarScanner {
    private struct AppInfo {
        let pid: pid_t
        let bundleID: String?
        let name: String
        /// What its icons are saved under. Never the process number: that's a new
        /// one every time the app opens.
        let saveName: String
    }

    /// Call on the main thread. The Accessibility work runs on background threads.
    /// An app that doesn't answer in time still has the icons in `known`.
    static func scan(known: [MenuBarItem]) async -> [MenuBarItem] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.processIdentifier != ownPID }
            .map { app in
                let name = app.localizedName ?? "App"
                return AppInfo(pid: app.processIdentifier, bundleID: app.bundleIdentifier, name: name,
                               saveName: app.bundleIdentifier ?? app.executableURL?.lastPathComponent ?? name)
            }

        return await Task.detached(priority: .userInitiated) {
            let lock = NSLock()
            var found: [MenuBarItem] = []
            DispatchQueue.concurrentPerform(iterations: apps.count) { index in
                let items = items(for: apps[index]) ?? known.filter { $0.pid == apps[index].pid }
                guard !items.isEmpty else { return }
                lock.lock()
                found.append(contentsOf: items)
                lock.unlock()
            }
            return placed(numbered(found), known: known).sorted { $0.frame.minX < $1.frame.minX }
        }.value
    }

    /// Separate apps can share a bundle ID (every Python app does), and an icon's
    /// name must be its own. The first one opened keeps the plain one. Always from
    /// `baseID`: an icon kept from the last scan may have a number already.
    static func numbered(_ items: [MenuBarItem]) -> [MenuBarItem] {
        var seen: [String: Int] = [:]
        return items.sorted { $0.pid < $1.pid }.map { item in
            var item = item
            let count = seen[item.baseID, default: 0] + 1
            seen[item.baseID] = count
            item.id = count > 1 ? "\(item.baseID)#app\(count)" : item.baseID
            return item
        }
    }

    /// Puts each icon in its window (see `WindowMatch`). Looks again, for half a
    /// second at most, if a new icon's can't be told yet.
    private static func placed(_ items: [MenuBarItem], known: [MenuBarItem]) -> [MenuBarItem] {
        var items = items
        let before = items.map { item in known.first { $0.pid == item.pid && $0.baseID == item.baseID } }
        for attempt in 0..<4 {
            if attempt > 0 {
                usleep(150_000)
                for index in items.indices { items[index].frame = AX.frame(of: items[index].element) ?? items[index].frame }
            }
            // Perch's stretched divider spans thousands of points; an icon
            // that's turned off could seem to be inside it.
            let windows = WindowInfo.icons().filter { $0.frame.width < 2000 }
            let icons = zip(items, before).map { item, last in
                WindowMatch.Icon(frame: item.frame, known: last?.windowID, wasOff: last.map { $0.windowID == nil } ?? false)
            }
            let match = WindowMatch.windows(for: icons, among: windows)
            for (index, window) in match.found.enumerated() {
                items[index].windowID = window?.id
                items[index].window = window?.frame
                // An icon is centered in its window, so this is where it really is.
                if let window, abs(window.frame.midX - items[index].frame.midX) > 8 {
                    items[index].frame.origin.x = window.frame.midX - items[index].frame.width / 2
                    items[index].frame.origin.y = window.frame.midY - items[index].frame.height / 2
                }
            }
            if match.isSure { break }
        }
        return items
    }

    /// Nil if the app doesn't answer.
    private static func items(for app: AppInfo) -> [MenuBarItem]? {
        let appElement = AXUIElementCreateApplication(app.pid)
        // A hung app must not stall the scan.
        AXUIElementSetMessagingTimeout(appElement, 0.25)

        guard let extras = AX.element(appElement, "AXExtrasMenuBar") else { return isStuck(appElement) ? nil : [] }
        let children = AX.elements(extras, kAXChildrenAttribute)

        var result: [MenuBarItem] = []
        for (index, child) in children.enumerated() {
            // Later presses and frame checks go to the item itself; keep them short too.
            AXUIElementSetMessagingTimeout(child, 0.25)
            // No answer in time isn't "no name": the icon would get another one's settings.
            var name: CFTypeRef?
            if AXUIElementCopyAttributeValue(child, kAXIdentifierAttribute as CFString, &name) == .cannotComplete { return nil }
            // Some apps put their status in it ("OneDrive — Personal\nBacked up
            // and synced"), which would make it a new icon every time that
            // changes. The first line is the name.
            let identifier = (name as? String).flatMap { $0.isEmpty ? nil : MenuBarItem.stable($0) }

            guard let frame = AX.frame(of: child), frame.width > 0, frame.height > 0 else {
                if isStuck(child) { return nil }
                continue
            }
            let label = AX.string(child, kAXDescriptionAttribute) ?? AX.string(child, kAXTitleAttribute)
            // Two items can share an identifier (two Live Activities from one app).
            var id = "\(app.saveName)#\(identifier ?? String(index))"
            if result.contains(where: { $0.id == id }) { id += "#\(index)" }

            result.append(MenuBarItem(
                id: id,
                baseID: id,
                element: child,
                pid: app.pid,
                bundleID: app.bundleID,
                appName: app.name,
                identifier: identifier,
                label: label,
                frame: frame
            ))
        }
        return result
    }

    private static func isStuck(_ element: AXUIElement) -> Bool {
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .cannotComplete
    }
}

/// Typed Accessibility reads. Core Foundation casts never fail at runtime,
/// so each helper checks the value's real type before handing it back.
enum AX {
    static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = raw(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
        guard let value = raw(element, name), CFGetTypeID(value) == CFArrayGetTypeID(),
              let array = value as? [AnyObject]
        else { return [] }
        return array.compactMap { item in
            CFGetTypeID(item) == AXUIElementGetTypeID() ? (item as! AXUIElement) : nil
        }
    }

    /// Several attributes in one round trip. Nil for ones it doesn't have, or for all of it if there's no answer.
    static func values(_ element: AXUIElement, _ names: [String]) -> [CFTypeRef?]? {
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &result) == .success,
              let values = result as? [CFTypeRef], values.count == names.count else { return nil }
        return values.map { CFGetTypeID($0) == AXValueGetTypeID() && AXValueGetType($0 as! AXValue) == .axError ? nil : $0 }
    }

    static func string(_ element: AXUIElement, _ name: String) -> String? {
        guard let value = raw(element, name), CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        let string = value as! String
        return string.isEmpty ? nil : string
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        guard let position = axValue(element, kAXPositionAttribute),
              let size = axValue(element, kAXSizeAttribute)
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin),
              AXValueGetValue(size, .cgSize, &extent)
        else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    private static func axValue(_ element: AXUIElement, _ name: String) -> AXValue? {
        guard let value = raw(element, name), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }

    static func raw(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
