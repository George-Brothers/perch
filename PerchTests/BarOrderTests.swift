import Testing

struct BarOrderTests {
    /// Makes the moves on a list, the way the menu bar would.
    private func bar(_ start: [Int], after moves: [BarOrder.Move<Int>]) -> [Int] {
        var bar = start
        for move in moves {
            bar.removeAll { $0 == move.item }
            bar.insert(move.item, at: move.before.flatMap(bar.firstIndex) ?? bar.count)
        }
        return bar
    }

    /// Every way to order the divider (0) and four icons, from one start.
    @Test func movesReachAnyOrder() {
        func orders(_ items: [Int]) -> [[Int]] {
            items.isEmpty ? [[]] : items.flatMap { first in orders(items.filter { $0 != first }).map { [first] + $0 } }
        }
        let start = [1, 2, 0, 3, 4]
        for target in orders(start) {
            let moves = BarOrder.moves(from: start, to: target, post: 0)
            #expect(bar(start, after: moves) == target)
            #expect(!moves.contains { $0.item == 0 }, "the divider never moves")
            #expect(moves.count <= 4)
        }
    }

    @Test func nothingMovesWhenItsRight() {
        #expect(BarOrder.moves(from: [1, 0, 2, 3], to: [1, 0, 2, 3], post: 0).isEmpty)
    }

    @Test func oneIconOutOfPlaceIsOneMove() {
        #expect(BarOrder.moves(from: [0, 1, 2, 3, 4], to: [0, 2, 3, 4, 1], post: 0) == [.init(item: 1, before: nil)])
    }

    /// Hiding makes the room that showing needs.
    @Test func hidingComesBeforeShowing() {
        #expect(BarOrder.moves(from: [1, 0, 2], to: [2, 0, 1], post: 0).map(\.item) == [2, 1])
    }

    @Test func theSameNameTwiceDoesntCrash() {
        _ = BarOrder.moves(from: [1, 1, 0, 2], to: [2, 0, 1, 1], post: 0)
    }

    @Test func whatFitsIsCountedFromTheRight() {
        #expect(BarOrder.fitting([10, 50, 20, 30], in: 60) == 2)
        #expect(BarOrder.fitting([10, 20], in: 30) == 2)
        #expect(BarOrder.fitting([10], in: 5) == 0)
        #expect(BarOrder.fitting([], in: 5) == 0)
    }
}
