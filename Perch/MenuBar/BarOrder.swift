/// Works out the fewest moves that turn one order of icons into another.
enum BarOrder {
    struct Move<ID: Hashable>: Equatable {
        let item: ID
        /// The one it goes directly left of. Nil: the right end.
        let before: ID?
    }

    /// Moves that take `current` to `target` (both left to right, the same
    /// members). `post` never moves: it's the divider, and icons cross it.
    ///
    /// The longest run that's already in order stays put. The rest move one at
    /// a time, right to left, each next to one that's already in place. Icons
    /// left of the post go first, so hiding makes room before showing needs it.
    static func moves<ID: Hashable>(from current: [ID], to target: [ID], post: ID) -> [Move<ID>] {
        let place = Dictionary(uniqueKeysWithValues: current.enumerated().map { ($1, $0) })
        let target = target.filter { place[$0] != nil }
        guard let postIndex = target.firstIndex(of: post), let postPlace = place[post] else { return [] }
        let left = target[..<postIndex], right = target[(postIndex + 1)...]
        let staying = longestRun(left.filter { place[$0]! < postPlace }, place)
            .union(longestRun(right.filter { place[$0]! > postPlace }, place))
        func moves(_ side: ArraySlice<ID>) -> [Move<ID>] {
            side.indices.reversed().compactMap { i in
                staying.contains(target[i]) ? nil : Move(item: target[i], before: i + 1 < target.count ? target[i + 1] : nil)
            }
        }
        return moves(left) + moves(right)
    }

    /// The longest part of `wanted` whose places are already in order.
    private static func longestRun<ID: Hashable>(_ wanted: [ID], _ place: [ID: Int]) -> Set<ID> {
        var length = [Int](repeating: 1, count: wanted.count)
        var previous = [Int?](repeating: nil, count: wanted.count)
        for i in wanted.indices {
            for j in 0..<i where place[wanted[j]]! < place[wanted[i]]! && length[j] + 1 > length[i] {
                length[i] = length[j] + 1
                previous[i] = j
            }
        }
        var run = Set<ID>()
        var link = wanted.indices.max { length[$0] < length[$1] }
        while let i = link {
            run.insert(wanted[i])
            link = previous[i]
        }
        return run
    }

    /// How many of `widths`, counted from the right, fit in `room`. The first
    /// one that doesn't fit stops the count: order is priority.
    static func fitting(_ widths: [Double], in room: Double) -> Int {
        var left = room
        var count = 0
        for width in widths.reversed() {
            guard width <= left else { break }
            left -= width
            count += 1
        }
        return count
    }
}
