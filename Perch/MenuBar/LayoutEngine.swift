import AppKit
import Combine
import os

/// Keeps the menu bar arranged: as many icons as fit stay right of the divider,
/// in your order, and the rest go left of it (into Perch's bar).
///
/// The divider never moves; icons cross it (see `IconMover`). The bar itself is
/// the record of the order: every pass looks at where icons really are, moves
/// the ones that are out of place, and looks again.
///
/// It reacts to events only (launch, a change in Arrange, a display change,
/// wake, an app opening or quitting) and moves nothing when the bar is right.
@MainActor
final class LayoutEngine: ObservableObject {
    @Published private(set) var items: [MenuBarItem] = []
    @Published private(set) var hasScanned = false
    /// Icons are being moved right now.
    @Published private(set) var isArranging = false

    private let preferences: Preferences
    private let permissions: Permissions
    private let menuBar: MenuBarController
    private let log = Logger(subsystem: "com.georgebrothers.perch", category: "layout")
    private var cancellables = Set<AnyCancellable>()
    private var observers: [NSObjectProtocol] = []
    private var appsObservation: NSKeyValueObservation?
    private var pendingArrange: DispatchWorkItem?
    private var latestArrange = Date.distantFuture
    private var arrangeAgain = false
    /// How many times in a row a pass waited for a menu.
    private var deferrals = 0

    init(preferences: Preferences, permissions: Permissions, menuBar: MenuBarController) {
        self.preferences = preferences
        self.permissions = permissions
        self.menuBar = menuBar
        observeTriggers()
    }

    // MARK: - What you ask for

    /// Something in the shown part of the bar that Arrange can place.
    enum Spot: Hashable {
        case icon(String)
        case perch
    }

    /// What an icon goes just left of.
    enum Anchor: Equatable {
        case icon(String)
        /// The left end of the shown icons.
        case divider
        case perch
        /// The right end of the icons, just before the clock and Control Center.
        case end
    }

    /// The order you just set, left to right, until the bar matches it.
    /// Includes icons there's no room for.
    private var queued: [Spot]? {
        didSet {
            let bar = queued.map { fitting($0, asked: true) }
            if bar != queuedBar { queuedBar = bar }
        }
    }
    /// What will show once the moves are done, for Arrange to draw meanwhile.
    @Published private(set) var queuedBar: [Spot]?
    /// Goes up with every change, so a pass clears only the order it applied.
    private var queuedRevision = 0

    /// Something to tell you in Arrange about the last move, if it didn't work.
    @Published private(set) var notice: String?

    /// Icons macOS wouldn't move. Left alone until something changes, so
    /// Perch doesn't keep trying.
    private var stuck: Set<String> = []

    /// The icons in `queued` you moved yourself.
    private var placed: Set<String> = []

    var hasQueuedMoves: Bool { queued != nil }

    /// Arrange closed: you've seen its note.
    func clearNotice() { notice = nil }

    /// Moves an icon to a spot, from Arrange or Perch's bar, ending up shown or
    /// hidden. False if it isn't possible right now.
    @discardableResult
    func place(_ item: MenuBarItem, before anchor: Anchor, shown: Bool) -> Bool {
        guard canMove() else { return false }
        var order = queued ?? shownOrder(in: items)
        order.removeAll { $0 == .icon(item.key) }
        if shown {
            // You asked to see it: far enough right that it fits, even if that
            // sends the leftmost icon to Hidden.
            let index = max(insertionIndex(for: anchor, in: order), firstFit(for: .icon(item.key), in: order))
            order.insert(.icon(item.key), at: index)
        } else {
            setHiddenOrder(item.key, before: anchor, shown: order)
        }
        preferences.setPriority(shown ? .shown : .hidden, for: item.key)
        stuck.remove(item.key)
        placed.insert(item.key)
        queue(order)
        return true
    }

    /// Where to put Perch's own item (its line or icon), from Arrange.
    func placePerch(before anchor: Anchor) {
        guard canMove() else { return }
        var order = queued ?? shownOrder(in: items)
        order.removeAll { $0 == .perch }
        order.insert(.perch, at: insertionIndex(for: anchor, in: order))
        queue(order)
    }

    private func canMove() -> Bool {
        if MenuBarSpacing.isApplying {
            notice = "Perch is restarting to apply the new spacing. Try again in a moment."
            return false
        }
        return permissions.hasAccessibility
    }

    private func queue(_ order: [Spot]) {
        notice = nil
        deferrals = 0
        queuedRevision += 1
        queued = order
        // Right away: you just dropped it.
        scheduleArrange(after: 0.02)
    }

    /// Everything set to show, left to right, in the order you gave it. Icons
    /// that are new go by where they are.
    private func shownOrder(in items: [MenuBarItem]) -> [Spot] {
        let bar = orderInBar(of: items)
        return canLearnOrder ? bar : inYourOrder(bar)
    }

    /// The same, as they are in the bar now. The ones there's no room for are
    /// left of the divider, so they come first.
    private func orderInBar(of items: [MenuBarItem]) -> [Spot] {
        var spots: [(x: CGFloat, spot: Spot)] = items
            .filter { $0.isInMenuBar && $0.isMovable && preferences.priority(for: $0.key) == .shown }
            .map { ($0.frame.midX, .icon($0.key)) }
        if let perch = menuBar.perchFrame() { spots.append((perch.midX, .perch)) }
        return spots.sorted { $0.x < $1.x }.map(\.spot)
    }

    /// The order you gave the icons, in Arrange or by ⌘-dragging them. Never just
    /// what the bar shows: macOS shuffles icons when there's no room, and an app
    /// that restarts can come back somewhere else.
    private var yourOrder: [Spot] = (UserDefaults.standard.stringArray(forKey: orderKey) ?? [])
        .filter { !MenuBarItem.isProcessNumber($0) }.map { $0.isEmpty ? .perch : .icon($0) } {
        didSet {
            guard yourOrder != oldValue else { return }
            UserDefaults.standard.set(yourOrder.map { if case .icon(let key) = $0 { key } else { "" } }, forKey: Self.orderKey)
        }
    }
    private static let orderKey = "shownOrder"

    /// Keeps the place of icons that aren't in the bar now: right of the one they were right of.
    private func remember(_ order: [Spot]) {
        var order = order
        for (index, spot) in yourOrder.enumerated() where !order.contains(spot) {
            let left = yourOrder[..<index].last
            order.insert(spot, at: left.flatMap(order.firstIndex).map { $0 + 1 } ?? 0)
        }
        yourOrder = order
    }

    /// You ⌘-dragged something in the menu bar, so the order there may be a new one of yours.
    private var hasDragged = false
    private var canLearnOrder: Bool { hasDragged && !isOverfull && !PointerGuard.isButtonDown }

    func userDragged() {
        hasDragged = true
        Task {
            await IconMover.waitForButtons()
            try? await Task.sleep(for: .seconds(1)) // macOS slides it into place
            refresh()
        }
    }

    /// More icons are right of the divider than there's room for. Something Perch
    /// can't see yet may take room too (macOS's recording sign), so also look for
    /// an icon that's been pushed under the notch.
    private var isOverfull: Bool {
        guard let room, let screen = menuBar.screen else { return false }
        let shown = items.filter { $0.section == .shown && $0.isMovable && !stuck.contains($0.key) }
        return shown.reduce(perchBarWidth ?? 0) { $0 + $1.barWidth } > room
            || shown.contains { $0.barMinX < Self.leftBound(of: screen) }
    }

    private func inYourOrder(_ spots: [Spot]) -> [Spot] {
        let present = Set(spots)
        var known = yourOrder.filter(present.contains)
        let isKnown = Set(known)
        return spots.map { isKnown.contains($0) ? known.removeFirst() : $0 }
    }

    private func insertionIndex(for anchor: Anchor, in order: [Spot]) -> Int {
        switch anchor {
        case .icon(let key): return order.firstIndex(of: .icon(key)) ?? order.count
        case .perch: return order.firstIndex(of: .perch) ?? order.count
        case .end: return order.count
        case .divider: return 0
        }
    }

    // MARK: - What Arrange and Perch's bar draw

    /// Perch's own x position, so Arrange can show where it sits among the icons.
    @Published private(set) var perchMinX: CGFloat?
    /// How much of the bar Perch's item takes up.
    @Published private(set) var perchWidth: CGFloat?
    /// Room for icons in the bar on this screen, in points.
    @Published private(set) var room: CGFloat?
    /// The room a MacBook's own screen would have, when you're on another
    /// display. Learned the last time Perch saw the built-in screen.
    @Published private(set) var laptopRoom: CGFloat?

    /// Set to show, but in Hidden because the menu bar is full.
    func isWaitingForRoom(_ item: MenuBarItem) -> Bool {
        item.section == .hidden && item.isMovable && preferences.priority(for: item.key) == .shown
    }

    /// How wide the screen with Perch's menu bar is, so its strips can fit it.
    var barScreenWidth: CGFloat {
        (menuBar.screen ?? NSScreen.main)?.visibleFrame.width ?? 1400
    }

    /// Icons in Perch's bar in your order (Perch keeps it, so reordering them
    /// never touches their apps). Icons you haven't ordered follow, in bar order.
    func inHiddenOrder(_ items: [MenuBarItem]) -> [MenuBarItem] {
        let order = preferences.hiddenOrder
        return items.sorted { a, b in
            let ia = order.firstIndex(of: a.key) ?? .max
            let ib = order.firstIndex(of: b.key) ?? .max
            return ia != ib ? ia < ib : a.frame.minX < b.frame.minX
        }
    }

    /// Puts `key` just before `anchor` in Perch's bar (at the end for anything
    /// else), among the icons not in `shown`.
    private func setHiddenOrder(_ key: String, before anchor: Anchor, shown: [Spot]) {
        let showing = Set(shown)
        let present = inHiddenOrder(items.filter {
            $0.isInMenuBar && $0.isMovable && $0.key != key && !showing.contains(.icon($0.key))
        }).map(\.key)
        // Apps that aren't open keep their place.
        var order = preferences.hiddenOrder.filter { $0 != key && !showing.contains(.icon($0)) }
        order += present.filter { !order.contains($0) }
        if case .icon(let next) = anchor, let index = order.firstIndex(of: next) {
            order.insert(key, at: index)
        } else {
            order.append(key)
        }
        preferences.hiddenOrder = order
    }

    // MARK: - Scanning

    /// Rescans so what's drawn is current. Cheap; runs when Arrange or Perch's bar opens.
    func refresh() {
        // A pass in progress publishes its own scan.
        guard !isArranging else { return }
        Task { if !isArranging { await scan() } }
        barMayBeBack()
    }

    /// Rescans and returns the icons, for callers that need them right away.
    func rescan() async -> [MenuBarItem] {
        isArranging ? items : await scan()
    }

    /// Counts scans as they start, and the latest one that's been used. Two can
    /// overlap, and the older one must not replace what the newer one found.
    private var scansStarted = 0
    private var scanUsed = 0

    /// When macOS's recording sign came up, if it's there. A screenshot brings it
    /// up for about three seconds, which isn't worth moving icons out and back for.
    private var signSince: Date?
    private static let signGrace: TimeInterval = 5

    /// The divider's right edge at the last scan.
    private var scannedEdge: CGFloat?

    @discardableResult
    private func scan() async -> [MenuBarItem] {
        permissions.refreshAccessibility()
        guard permissions.hasAccessibility else {
            items = []
            return []
        }
        scansStarted += 1
        let number = scansStarted
        let found = await MenuBarScanner.scan(known: items)
        guard number > scanUsed else { return items }
        scanUsed = number
        // The divider's right edge is where hidden icons end, stretched or not.
        let edge = menuBar.dividerFrame()?.maxX
        scannedEdge = edge
        MenuBarGeometry.iconOwners = Set(found.map(\.pid))
        if !found.contains(where: { $0.isRecordingSign && $0.isInMenuBar }) { signSince = nil } else if signSince == nil { signSince = Date() }
        items = found.map { item in
            var item = item
            if !item.isInMenuBar {
                item.section = .notShowing
            } else if let edge, item.frame.midX < edge {
                item.section = .hidden
            } else {
                item.section = .shown
            }
            return item
        }
        perchMinX = menuBar.perchFrame()?.minX
        perchWidth = perchBarWidth
        hasScanned = true
        measureRoom()
        remember(shownOrder(in: items))
        if canLearnOrder { hasDragged = false }
        return items
    }

    // MARK: - Arranging

    /// Asks for a pass after `delay`. Repeated requests collapse into one,
    /// which can be put off ten seconds at most (an icon may never stop changing).
    func scheduleArrange(after delay: TimeInterval = 0.4) {
        if pendingArrange == nil { latestArrange = Date().addingTimeInterval(10) }
        let delay = max(0, min(delay, latestArrange.timeIntervalSinceNow))
        pendingArrange?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingArrange = nil
            Task { await self?.arrange() }
        }
        pendingArrange = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Something in the bar changed by itself: an app opened, say.
    private func triggered(after delay: TimeInterval) {
        // Your own drop is due sooner; its pass covers this too. (Unless it
        // had to give up: the screen locked, say.)
        guard queued == nil || pendingArrange == nil && !isArranging else { return }
        stuck = []
        scheduleArrange(after: delay)
    }

    /// One pass: move what's out of place, look again, and aim differently at
    /// anything that missed.
    private func arrange() async {
        // Perch is about to restart.
        guard !isStopping, !MenuBarSpacing.isApplying else { return }
        guard !isArranging else {
            arrangeAgain = true
            return
        }
        guard permissions.hasAccessibility else {
            queued = nil
            placed = []
            return
        }
        // Everything is out for a moment (to picture the icons, say).
        if menuBar.isRevealed {
            if queued != nil { scheduleArrange(after: 0.5) }
            return
        }
        // While the screen is locked the bar isn't drawn; unlocking starts a pass.
        // Nor in a full-screen Space; leaving it does too.
        guard !AppRestarter.screenIsLocked else { return }
        guard isBarShowing else {
            waitsForBar = true
            // A bar that hides automatically doesn't say when it's back.
            if queued != nil { scheduleArrange(after: 1) }
            return
        }
        // A press in the menu bar can close other apps' pop-ups, so moves you
        // didn't ask for wait for a pause in your typing and clicking.
        guard queued != nil || isIdle else {
            scheduleArrange(after: 0.5)
            return
        }
        // A move would close an open menu; wait for it.
        if MenuBarGeometry.isMenuOpen() {
            if deferrals == 0 { log.notice("waiting: a menu is open") }
            deferrals += 1
            scheduleArrange(after: queued == nil ? 2 * Double(deferrals) : 0.5)
            return
        }
        deferrals = 0
        isArranging = true
        defer {
            endMoves()
            // An icon came or went while Perch was looking.
            if let edge = menuBar.dividerFrame()?.maxX, let scannedEdge, abs(edge - scannedEdge) > 0.5 { triggered(after: 1.5) }
        }

        // An app coming or going makes the icons slide; one could be mistaken for another.
        if queued == nil { await Task.detached(priority: .userInitiated) { IconMover.waitUntilStill() }.value }
        await scan()
        let asked = queued != nil
        var overflowBefore: Set<String> = []
        if asked { overflowBefore = Set(items.filter(isWaitingForRoom).map(\.key)) }
        // Set once, for the whole pass: a move that missed must not change the goal.
        // Dropping another icon does, and starts a new pass.
        let order = queued ?? shownOrder(in: items)
        let revision = queuedRevision
        let started = Date()
        var total = 0
        for aim in IconMover.Aim.allCases {
            let moves = neededMoves(for: order)
            log.debug("\(aim.rawValue, privacy: .public): \(moves.count, privacy: .public) to move, divider at \(Int(self.menuBar.dividerFrame()?.maxX ?? -1), privacy: .public)")
            guard !moves.isEmpty else { break }
            if !asked, total == 0, let signSince, case let left = Self.signGrace + signSince.timeIntervalSinceNow, left > 0 {
                scheduleArrange(after: left + 0.1)
                return
            }
            for move in moves {
                await IconMover.waitForButtons()
                // You dropped another one, opened a menu or got back to work: start over with what's true now.
                guard queuedRevision == revision, canGoOn, asked || isIdle, !MenuBarGeometry.isMenuOpen() else {
                    arrangeAgain = true
                    return
                }
                menuBar.barWillChange()
                if await !perform(move, aim: aim), PointerGuard.isButtonDown {
                    // You were holding a button all along; that's not the icon's fault.
                    arrangeAgain = true
                    return
                }
                total += 1
            }
            await scan()
        }
        // The bar may have gone out of view: a move that failed then isn't the icon's fault.
        guard queuedRevision == revision, canGoOn else {
            arrangeAgain = true
            return
        }
        let missed = neededMoves(for: order)
        if total > 0 {
            let time = Int(Date().timeIntervalSince(started) * 1000)
            log.notice("made \(total, privacy: .public) moves in \(time, privacy: .public) ms; \(missed.count, privacy: .public) didn't land")
        }
        if asked, missed.isEmpty { remember(order) } else if asked, !isOverfull { remember(orderInBar(of: items)) }
        giveUp(on: missed, asked: asked)
        if asked, notice == nil {
            let pushed = items.filter { isWaitingForRoom($0) && !overflowBefore.contains($0.key) }.map(\.displayName)
            if !pushed.isEmpty {
                notice = "The menu bar is full, so \(pushed.formatted(.list(type: .and))) moved to Hidden."
            }
        }
        queued = nil
        placed = []
    }

    private func endMoves() {
        isArranging = false
        menuBar.barSettled()
        guard arrangeAgain else { return }
        arrangeAgain = false
        scheduleArrange(after: hasQueuedMoves ? 0.02 : 0.4)
    }

    /// Set when Perch quits: no new moves after the one under way.
    var isStopping = false

    /// Checked before every move.
    private var canGoOn: Bool { !isStopping && !MenuBarSpacing.isApplying && !AppRestarter.screenIsLocked && isBarShowing }

    /// No typing, clicking or scrolling for a moment. Moving the pointer is fine.
    private var isIdle: Bool {
        [CGEventType.keyDown, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .scrollWheel].allSatisfy {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) > 0.7
        }
    }

    /// A pass was due while a full-screen Space hid the bar.
    private var waitsForBar = false

    /// Whether the menu bar Perch is in is drawn. In a full-screen Space it isn't, and an
    /// icon dropped where it would be is off the bar: macOS turns that icon off.
    private var isBarShowing: Bool {
        guard let bar = menuBar.screen?.topDownFrame else { return false }
        return WindowInfo.icons().contains { $0.isOnScreen && $0.frame.width < 2000 && $0.frame.minX < bar.maxX && $0.frame.maxX > bar.minX && abs($0.frame.minY - bar.minY) < 1 }
    }

    private func barMayBeBack() {
        guard waitsForBar else { return }
        waitsForBar = false
        triggered(after: 1)
    }

    /// macOS wouldn't move these: go by where they are, so Arrange shows the
    /// truth and Perch doesn't keep trying.
    private func giveUp(on moves: [BarOrder.Move<Post>], asked: Bool) {
        for case .spot(.icon(let key)) in moves.map(\.item) {
            stuck.insert(key)
            guard let item = items.first(where: { $0.key == key }) else { continue }
            log.error("macOS didn't move \(item.displayName, privacy: .public)")
            // One that was waiting for room, say, keeps your choice.
            guard asked, placed.contains(key) else { continue }
            preferences.setPriority(item.section == .hidden ? .hidden : .shown, for: key)
            notice = "macOS wouldn't move \(item.displayName)."
        }
    }

    /// Everything a pass puts in order.
    private enum Post: Hashable {
        case spot(Spot)
        case divider
    }

    /// What's out of place now, as moves. `order` is everything set to show.
    private func neededMoves(for order: [Spot]) -> [BarOrder.Move<Post>] {
        guard let divider = menuBar.dividerFrame() else { return [] }
        var placed: [(x: CGFloat, spot: Spot)] = items
            .filter { $0.isInMenuBar && $0.isMovable && !stuck.contains($0.key) && $0.key != visitor }
            .map { ($0.frame.midX, .icon($0.key)) }
        if let perch = menuBar.perchFrame() { placed.append((perch.midX, .perch)) }
        placed.sort { $0.x < $1.x }
        let left = placed.filter { $0.x < divider.maxX }.map(\.spot)
        var right = placed.filter { $0.x >= divider.maxX }.map(\.spot)
        // macOS doesn't draw icons there's no room for, and shuffles the rest until they fit.
        if isOverfull { right = inYourOrder(right) }

        // Icons that appeared since then go at the left end, where macOS puts new ones.
        let present = Set(placed.map(\.spot))
        var order = order.filter(present.contains)
        for spot in shownOrder(in: items) where present.contains(spot) && !order.contains(spot) { order.insert(spot, at: 0) }
        let shown = fitting(order, asked: queued != nil)
        let showing = Set(shown)
        let waiting = order.filter { !showing.contains($0) }

        // Left of the divider only the waiting ones have an order to keep: it
        // says which comes back first when there's room.
        var next = waiting.makeIterator()
        let isWaiting = Set(waiting)
        let hidden = (left + right).filter { !showing.contains($0) }.map { isWaiting.contains($0) ? next.next() ?? $0 : $0 }
        return BarOrder.moves(
            from: left.map(Post.spot) + [.divider] + right.map(Post.spot),
            to: hidden.map(Post.spot) + [.divider] + shown.map(Post.spot),
            post: .divider
        )
    }

    private func perform(_ move: BarOrder.Move<Post>, aim: IconMover.Aim, settling: useconds_t = 20_000) async -> Bool {
        guard let icon = location(of: move.item),
              let target = if let before = move.before { location(of: before) } else { fixedIcon } else { return false }
        return await Task.detached(priority: .userInitiated) {
            IconMover.move(icon, leftOf: target, aim: aim, settling: settling)
        }.value
    }

    // MARK: - A visit

    /// A hidden icon that's in the menu bar only while its menu is open.
    /// Passes leave it where it is.
    private var visitor: String?

    /// Brings a hidden icon into the menu bar, and only that one: at the left
    /// end if there's room, else next to Control Center so the notch can't
    /// cover it. False if macOS didn't move it.
    func bringOut(_ item: MenuBarItem) async -> Bool {
        for _ in 0..<60 where isArranging { try? await Task.sleep(for: .milliseconds(50)) }
        guard !isArranging, permissions.hasAccessibility, canGoOn else {
            putBack() // the one before it
            return false
        }
        isArranging = true
        defer { endMoves() }
        visitor = item.key
        let shown = items.filter { $0.section == .shown && $0.isMovable }.sorted { $0.frame.minX < $1.frame.minX }
        let used = shown.reduce(0) { $0 + $1.barWidth } + (perchBarWidth ?? 0)
        let first = shown.first.map { Post.spot(.icon($0.key)) }
        let before = used + item.barWidth <= (room ?? 0) ? first : nil
        for aim in IconMover.Aim.allCases {
            await IconMover.waitForButtons()
            guard canGoOn else { break }
            menuBar.barWillChange()
            _ = await perform(.init(item: .spot(.icon(item.key)), before: before), aim: aim, settling: 6_000)
            let icon = location(of: .spot(.icon(item.key)))
            let x = await Task.detached(priority: .userInitiated) { icon?.window(among: WindowInfo.icons())?.frame.midX }.value
            if let x, let edge = menuBar.dividerFrame()?.maxX, x > edge { return true }
        }
        putBack()
        return false
    }

    /// Its menu closed: back to Hidden.
    func putBack() {
        guard visitor != nil else { return }
        visitor = nil
        scheduleArrange(after: 0.1)
    }

    /// Something in the bar, for `IconMover` to find the moment it's needed: the
    /// move before this one shifted it.
    private func location(of post: Post) -> IconMover.Place? {
        switch post {
        case .divider: menuBar.dividerFrame().map(IconMover.Place.frame)
        case .spot(.perch): menuBar.perchFrame().map(IconMover.Place.frame)
        case .spot(.icon(let key)): items.first { $0.key == key }.map { .icon($0.handle) }
        }
    }

    /// The first icon macOS keeps at the right end: Control Center or the clock.
    private var fixedIcon: IconMover.Place? {
        items.filter { $0.isFixed && $0.isInMenuBar && $0.section == .shown }.min { $0.barMinX < $1.barMinX }.map { .icon($0.handle) }
    }

    // MARK: - What fits

    /// How much wider the gap must be before a waiting icon comes back. An
    /// icon whose width keeps changing would otherwise go in and out.
    private static let slack: CGFloat = 12

    /// The part of `order` there's room for. Order is priority: icons nearest
    /// the right come first. Perch's own item always shows. `asked`: you set this
    /// order yourself, so an icon that just fits comes back too.
    private func fitting(_ order: [Spot], asked: Bool) -> [Spot] {
        guard let room else { return order }
        let icons = order.filter { $0 != .perch }
        let widths = icons.map { spot -> Double in
            guard case .icon(let key) = spot, let item = items.first(where: { $0.key == key }) else { return 0 }
            return item.barWidth + (item.section == .hidden && !asked ? Self.slack : 0)
        }
        let count = BarOrder.fitting(widths, in: room - (perchBarWidth ?? 0))
        let kept = Set(icons.suffix(count))
        return order.filter { $0 == .perch || kept.contains($0) }
    }

    /// Perch's item with the space macOS leaves around it.
    private var perchBarWidth: CGFloat? { menuBar.perchFrame().map { $0.width + CGFloat(MenuBarSpacing.current) } }

    /// The leftmost place in `order` where `spot` would still fit.
    private func firstFit(for spot: Spot, in order: [Spot]) -> Int {
        for index in 0...order.count {
            var trial = order
            trial.insert(spot, at: index)
            if fitting(trial, asked: true).contains(spot) { return index }
        }
        return order.count
    }

    private static let laptopWidthKey = "laptopBarWidth"

    /// How close to the notch macOS draws an icon. One a point closer isn't drawn at all.
    private static let notchGap: CGFloat = 20

    private static func leftBound(of screen: NSScreen) -> CGFloat {
        screen.auxiliaryTopRightArea.map { $0.minX + notchGap } ?? screen.frame.midX
    }

    /// Room between the notch (or the middle of the screen, where app menus
    /// can reach on screens without one) and the clock and Control Center.
    private func measureRoom() {
        guard let screen = menuBar.screen else { return }
        let inBar = items.filter { $0.isInMenuBar && MenuBarGeometry.isInMenuBar($0.frame, of: screen) }
        let leftBound = Self.leftBound(of: screen)
        let rightBound = inBar.filter(\.isFixed).map(\.barMinX).min() ?? screen.frame.maxX
        // Icons macOS places itself (Live Activities, the mic dot) or wouldn't move take room too.
        let reserved = inBar.filter { (!$0.isMovable && !$0.isFixed || stuck.contains($0.key)) && $0.section == .shown }.reduce(0) { $0 + $1.barWidth }
        let room = rightBound - leftBound - reserved
        if self.room != room { self.room = room }

        // On another display, also the room a MacBook's screen would have (the
        // part right of its notch, minus the same clock and Control Center).
        let defaults = UserDefaults.standard
        if let builtIn = NSScreen.screens.first(where: \.isBuiltIn) {
            defaults.set(Double(builtIn.frame.maxX - Self.leftBound(of: builtIn)), forKey: Self.laptopWidthKey)
        }
        var laptop: CGFloat?
        if !screen.isBuiltIn, let width = defaults.object(forKey: Self.laptopWidthKey) as? Double {
            laptop = CGFloat(width) - (screen.frame.maxX - rightBound) - reserved
        }
        if laptopRoom != laptop { laptopRoom = laptop }
    }

    // MARK: - Triggers

    private func observeTriggers() {
        menuBar.onReady = { [weak self] in self?.scheduleArrange(after: 0.3) }
        // A Live Activity came or went, or an icon changed width. Wait for it
        // to finish animating; a pass that changes nothing moves nothing.
        menuBar.onBarChange = { [weak self] in self?.triggered(after: 1.5) }
        menuBar.onDrag = { [weak self] in self?.userDragged() }

        // Accessibility granted after launch: list the icons and arrange them.
        permissions.$hasAccessibility
            .removeDuplicates()
            .dropFirst()
            .filter { $0 }
            .sink { [weak self] _ in
                self?.refresh()
                self?.triggered(after: 1)
            }
            .store(in: &cancellables)

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                MenuBarGeometry.forgetMenus()
                self?.triggered(after: 1.5)
            }
        })

        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.triggered(after: 1.5) }
        })

        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.triggered(after: 3) }
        })
        // Passes don't run while a full-screen Space hides the bar.
        observers.append(workspace.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.barMayBeBack()
            }
        })
        // Icons come and go with their apps, which changes what fits. Most
        // menu bar apps have no Dock icon, and those post no launch or quit
        // notifications, so watch the list of running apps instead.
        // Background-only helpers can't have icons; they're skipped.
        appsObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.old, .new]) { [weak self] _, change in
            let changed = (change.newValue ?? []) + (change.oldValue ?? [])
            // Control Center restarting is Perch's own doing; XPC services and
            // extensions (web content, view services) come and go and have no icons.
            guard changed.contains(where: {
                $0.activationPolicy != .prohibited && $0.bundleIdentifier != "com.apple.controlcenter"
                    && !["xpc", "appex"].contains($0.bundleURL?.pathExtension ?? "")
            }) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.triggered(after: 3) }
            }
        }
    }
}
