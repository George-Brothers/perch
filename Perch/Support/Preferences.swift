import AppKit
import Combine

enum PerchIconStyle: String, CaseIterable, Identifiable {
    case bird
    case chevron
    case dots

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bird: "Bird"
        case .chevron: "Chevron"
        case .dots: "Dots"
        }
    }

    /// The SF Symbol shown in the menu bar. `revealed` is true while hidden icons are showing.
    func symbolName(revealed: Bool) -> String {
        switch self {
        case .bird: revealed ? "bird.fill" : "bird"
        case .chevron: revealed ? "chevron.right" : "chevron.left"
        case .dots: revealed ? "ellipsis.circle.fill" : "ellipsis.circle"
        }
    }
}

/// What Perch puts in the menu bar for itself.
enum PerchBarItem: String, CaseIterable, Identifiable {
    /// Nothing: click empty menu bar space instead. Takes no room at all.
    case none
    /// A thin line where the hidden icons start.
    case line
    /// Perch's icon (see `PerchIconStyle`).
    case icon

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: "Nothing"
        case .line: "Line"
        case .icon: "Icon"
        }
    }
}

/// Where you want an icon. Its order in the bar is its priority: when the bar
/// runs out of room, the leftmost icons are hidden until there's room again.
enum IconPriority: String, CaseIterable, Identifiable {
    /// In the menu bar.
    case shown
    /// Only shown when you show hidden icons.
    case hidden

    var id: String { rawValue }

    /// Reads values saved by earlier versions too ("always", "auto", "hide").
    init?(stored: String) {
        switch stored {
        case "shown", "always", "auto": self = .shown
        case "hidden", "hide": self = .hidden
        default: return nil
        }
    }
}

/// Where Arrange opens: a bar under the menu bar, or over the menu bar itself.
enum ArrangeStyle: String, CaseIterable, Identifiable {
    case below
    case over

    var id: String { rawValue }

    var title: String {
        switch self {
        case .below: "Below the menu bar"
        case .over: "Over the menu bar"
        }
    }
}

/// User settings, stored in UserDefaults. Views bind to it directly.
@MainActor
final class Preferences: ObservableObject {
    static let shared = Preferences()

    private enum Key {
        static let iconStyle = "iconStyle"
        static let barItem = "barItem"
        static let priorities = "iconPriorities"
        static let drawerEnabled = "drawerEnabled"
        static let hiddenOrder = "hiddenOrder"
        static let arrangeStyle = "arrangeStyle"
        static let movesDirectly = "movesIconsDirectly"
    }

    private let defaults: UserDefaults

    @Published var iconStyle: PerchIconStyle {
        didSet { defaults.set(iconStyle.rawValue, forKey: Key.iconStyle) }
    }
    /// What Perch shows in the bar. Nothing by default: every icon's worth of
    /// space goes to your icons, and empty menu bar space does Perch's job.
    @Published var barItem: PerchBarItem {
        didSet { defaults.set(barItem.rawValue, forKey: Key.barItem) }
    }
    /// Priority per icon, keyed by `MenuBarItem.key`. Icons not listed are `.shown`.
    @Published private(set) var priorities: [String: IconPriority] {
        didSet { defaults.set(priorities.mapValues(\.rawValue), forKey: Key.priorities) }
    }
    /// Picture hidden icons exactly as they look in the menu bar, instead of
    /// showing app icons in Perch's bar. Off by default because it needs
    /// Screen Recording. (Saved under its old name, "drawerEnabled".)
    @Published var drawerEnabled: Bool {
        didSet { defaults.set(drawerEnabled, forKey: Key.drawerEnabled) }
    }

    /// Where Arrange opens.
    @Published var arrangeStyle: ArrangeStyle {
        didSet { defaults.set(arrangeStyle.rawValue, forKey: Key.arrangeStyle) }
    }

    /// The order of icons in Perch's bar, left to right, by `MenuBarItem.key`.
    @Published var hiddenOrder: [String] {
        didSet { defaults.set(hiddenOrder, forKey: Key.hiddenOrder) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.iconStyle: PerchIconStyle.bird.rawValue,
            Key.barItem: PerchBarItem.none.rawValue,
            Key.drawerEnabled: false,
        ])
        iconStyle = PerchIconStyle(rawValue: defaults.string(forKey: Key.iconStyle) ?? "") ?? .bird
        barItem = PerchBarItem(rawValue: defaults.string(forKey: Key.barItem) ?? "") ?? .none
        let stored = defaults.dictionary(forKey: Key.priorities) as? [String: String] ?? [:]
        var hidden = stored.compactMapValues(IconPriority.init(stored:)).filter { $0.value == .hidden }
        var order = defaults.stringArray(forKey: Key.hiddenOrder) ?? []
        if !defaults.bool(forKey: Key.movesDirectly) {
            // From before Perch could move every icon. Keys could have an
            // app's status in them, and icons it couldn't move sat in Hidden
            // without being marked: keep those where you're used to them.
            hidden = Dictionary((Array(hidden.keys) + order).map { (MenuBarItem.stable($0), .hidden) }) { a, _ in a }
            var seen = Set<String>()
            order = order.map(MenuBarItem.stable).filter { seen.insert($0).inserted }
            defaults.set(hidden.mapValues(\.rawValue), forKey: Key.priorities)
            defaults.set(order, forKey: Key.hiddenOrder)
            defaults.set(true, forKey: Key.movesDirectly)
        }
        priorities = hidden
        drawerEnabled = defaults.bool(forKey: Key.drawerEnabled)
        hiddenOrder = order
        arrangeStyle = ArrangeStyle(rawValue: defaults.string(forKey: Key.arrangeStyle) ?? "") ?? .below
    }

    func priority(for key: String) -> IconPriority {
        priorities[key] ?? .shown
    }

    func setPriority(_ priority: IconPriority, for key: String) {
        if priority == .shown {
            priorities.removeValue(forKey: key)
        } else {
            priorities[key] = priority
        }
    }
}
