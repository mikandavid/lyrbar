import XCTest
@testable import lyrbar

/// A menu bar that behaves like the real one, as recorded on macOS 26: an item
/// that does not fit is hidden and parked at the place it would have had, and
/// new neighbours grow into their final width.
private struct SimulatedMenuBar {
    static let notch: CGFloat = 948
    static let end: CGFloat = 1712
    var neighbours: [(width: CGFloat, addedAt: TimeInterval, isSeen: Bool)]
    var itemWidth: CGFloat

    /// As recorded: scaling up over 0.4 s, frames rounded outwards on each side.
    private func widths(at now: TimeInterval) -> [(width: CGFloat, predicted: CGFloat, isSeen: Bool)] {
        neighbours.map { neighbour in
            let age = max(0, now - neighbour.addedAt)
            let scale = age >= 0.45 ? 1 : 1 - 0.7 * exp(-7.5 * age)
            func outwards(_ length: CGFloat) -> CGFloat {
                min(length, (length / 2 * scale).rounded(.up) * 2)
            }
            let width = outwards(neighbour.width)
            return (width, MenuBarSnapshot.Item.finalWidth(
                width: width, height: outwards(34), fullHeight: 34), neighbour.isSeen)
        }
    }

    func isVisible(at now: TimeInterval) -> Bool {
        // Room is reserved for the final width from the start.
        let taken = neighbours.reduce(0) { $0 + $1.width }
        return Self.end - taken - itemWidth - StatusItemFit.padding >= Self.notch + 20
    }

    func snapshot(at now: TimeInterval) -> MenuBarSnapshot {
        var x = Self.end
        var others: [MenuBarSnapshot.Item] = []
        for neighbour in widths(at: now) {
            x -= neighbour.width
            if neighbour.isSeen { others.append(.init(minX: x, width: neighbour.predicted)) }
        }
        let window = itemWidth + StatusItemFit.padding
        return MenuBarSnapshot(own: .init(minX: x - window, width: window), isVisible: isVisible(at: now),
                               others: others, leftLimit: Self.notch)
    }

    /// The widest item that fits.
    var room: CGFloat {
        Self.end - Self.notch - neighbours.reduce(0) { $0 + $1.width }
            - StatusItemFit.clearance - StatusItemFit.padding
    }
}

private struct Outcome {
    var disappearances = 0
    var resizes = 0
    var hiddenTime: TimeInterval = 0
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state ^ (state >> 29)
    }
}

final class StatusItemFitTests: XCTestCase {
    private let usual: [CGFloat] = [144, 42, 42, 49, 38, 32]

    private func bar(_ width: CGFloat) -> SimulatedMenuBar {
        SimulatedMenuBar(neighbours: usual.map { ($0, -100, true) }, itemWidth: width)
    }

    /// Runs the bar and the item together. Moves and visibility changes arrive
    /// as events, like the notifications in the app.
    private func run(_ bar: inout SimulatedMenuBar, _ fit: inout StatusItemFit,
                     from start: TimeInterval, for duration: TimeInterval) -> Outcome {
        var outcome = Outcome()
        var checkAt = start
        var last: MenuBarSnapshot?
        var wasVisible = true
        // macOS takes a moment to follow a new width.
        var pending: (width: CGFloat, at: TimeInterval)?
        var now = start
        while now < start + duration {
            if let change = pending, now >= change.at {
                bar.itemWidth = change.width
                pending = nil
            }
            let snapshot = bar.snapshot(at: now)
            if wasVisible, !snapshot.isVisible { outcome.disappearances += 1 }
            wasVisible = snapshot.isVisible
            if !snapshot.isVisible { outcome.hiddenTime += 0.02 }
            let hasEvent = last?.own != snapshot.own || last?.isVisible != snapshot.isVisible
            if hasEvent || now >= checkAt {
                let decision = fit.update(snapshot, at: now)
                if let width = decision.width {
                    pending = (width, now + 0.12)
                    outcome.resizes += 1
                }
                checkAt = decision.checkAgain.map { now + $0 } ?? .infinity
            }
            last = snapshot
            now += 0.02
        }
        if let pending { bar.itemWidth = pending.width }
        return outcome
    }

    /// The rule before this fix: free space measured from the item's own place.
    func testTheSimulationShowsTheFlickerOfTheOldRule() {
        var bar = bar(335)
        bar.neighbours.append((76, 0, true))
        var disappearances = 0
        var wasVisible = true
        for step in 0..<100 {
            let snapshot = bar.snapshot(at: 1 + Double(step) * 0.1)
            if wasVisible, !snapshot.isVisible { disappearances += 1 }
            wasVisible = snapshot.isVisible
            // Visible, the item sits left of the old items and right of the new.
            let ownMaxX = snapshot.isVisible ? 1365 : snapshot.own.maxX
            bar.itemWidth = min(335, ownMaxX - 8 - 948 - 30)
        }
        XCTAssertGreaterThan(disappearances, 20)
    }

    func testMicrophoneIndicatorCausesOneResizeAndOneBack() {
        var bar = bar(335)
        var fit = StatusItemFit(preferred: 335, snapshot: bar.snapshot(at: 0))
        XCTAssertEqual(run(&bar, &fit, from: 0, for: 5).resizes, 0)

        bar.neighbours.append((76, 5, true))
        let during = run(&bar, &fit, from: 5, for: 60)
        XCTAssertEqual(during.disappearances, 1)
        XCTAssertEqual(during.resizes, 1)
        XCTAssertLessThan(during.hiddenTime, 0.35)
        XCTAssertEqual(bar.itemWidth, bar.room, accuracy: 16)

        bar.neighbours.removeLast()
        let after = run(&bar, &fit, from: 65, for: 10)
        XCTAssertEqual(after.disappearances, 0)
        XCTAssertEqual(after.resizes, 1)
        XCTAssertEqual(bar.itemWidth, 335)
    }

    func testRoomIsTheSameWhetherVisibleOrHiddenAndAtAnyWidth() {
        let widths: [CGFloat] = [80, 200, 379, 500, 700]
        let rooms = widths.map { StatusItemFit.room(in: bar($0).snapshot(at: 0)) }
        XCTAssertEqual(Set(rooms), [379])
    }

    func testFinalWidthIsAnUpperLimitFromTheFirstFrame() {
        // Frames recorded from a 126 pt wide item scaling into the menu bar.
        for (width, height) in [(38, 12), (48, 14), (64, 18), (78, 22), (98, 28), (116, 32)] {
            let predicted = MenuBarSnapshot.Item.finalWidth(
                width: CGFloat(width), height: CGFloat(height), fullHeight: 34)
            XCTAssertGreaterThanOrEqual(predicted, 126)
            XCTAssertLessThan(predicted, 142)
        }
        XCTAssertEqual(MenuBarSnapshot.Item.finalWidth(width: 126, height: 34, fullHeight: 34), 126)
    }

    @MainActor
    func testRecognisesItsOwnWindow() {
        let own = MenuBarSnapshot.Item(minX: 1051, width: 314)
        let clock = (number: 16, bounds: CGRect(x: 1568, y: 0, width: 144, height: 34))
        func find(_ x: CGFloat, _ width: CGFloat, known: Int? = nil) -> Int? {
            MenuBarReader.recognise(own, known: known, among: [
                clock, (number: 9, bounds: CGRect(x: x, y: 0, width: width, height: 34))])
        }
        XCTAssertEqual(find(1051, 314), 9)
        XCTAssertEqual(find(1158, 100), 9)               // scaling up around its center
        XCTAssertNil(find(980, 60))
        XCTAssertEqual(find(1158, 100, known: 7), 7)     // hidden, with a neighbour in its place
    }

    func testAnyMixOfNeighboursSettles() {
        for seed in 0..<60 {
            var random = SeededGenerator(state: UInt64(seed) &* 7919 &+ 1)
            let preferred = CGFloat.random(in: 120...700, using: &random).rounded()
            var bar = bar(0)
            var fit = StatusItemFit(preferred: preferred, snapshot: bar.snapshot(at: 0))
            bar.itemWidth = fit.width
            var now: TimeInterval = 0
            for _ in 0..<8 {
                if bar.neighbours.count > usual.count, Bool.random(using: &random) {
                    bar.neighbours.removeLast()
                } else if bar.neighbours.count < usual.count + 3 {
                    let width = CGFloat.random(in: 24...90, using: &random).rounded()
                    bar.neighbours.append((width, now, true))
                }
                let outcome = run(&bar, &fit, from: now, for: 40)
                now += 40
                XCTAssertLessThanOrEqual(outcome.disappearances, 1, "seed \(seed)")
                XCTAssertLessThanOrEqual(outcome.resizes, 2, "seed \(seed)")
                XCTAssertLessThan(outcome.hiddenTime, 0.35, "seed \(seed)")
                let best = min(preferred, max(StatusItemFit.minimum, bar.room))
                XCTAssertEqual(bar.itemWidth, best, accuracy: 16, "seed \(seed)")
            }
        }
    }

    func testSpaceTakenByAnUnseenItemDoesNotCauseALoop() {
        var bar = bar(335)
        var fit = StatusItemFit(preferred: 335, snapshot: bar.snapshot(at: 0))
        _ = run(&bar, &fit, from: 0, for: 2)
        bar.neighbours.append((76, 2, false))
        let first = run(&bar, &fit, from: 2, for: 50)
        XCTAssertEqual(first.disappearances, 1)
        XCTAssertTrue(bar.isVisible(at: 52))
        // It tries to grow again now and then, ever more rarely.
        XCTAssertLessThanOrEqual(run(&bar, &fit, from: 52, for: 600).disappearances, 4)

        bar.neighbours.removeLast()
        _ = run(&bar, &fit, from: 652, for: 700)
        XCTAssertEqual(bar.itemWidth, 335)
    }

    func testANeighbourThatKeepsChangingWidthDoesNotDragTheItemAlong() {
        var bar = bar(379)
        var fit = StatusItemFit(preferred: 379, snapshot: bar.snapshot(at: 0))
        var resizes = 0
        for second in 0..<120 {
            bar.neighbours[5].width = second % 3 == 0 ? 52 : 32
            resizes += run(&bar, &fit, from: Double(second), for: 1).resizes
        }
        XCTAssertLessThanOrEqual(resizes, 6)
        XCTAssertTrue(bar.isVisible(at: 120))
    }

    func testItemsHiddenOnPurposeAndHiddenMenuBarsAreLeftAlone() {
        var fit = StatusItemFit(preferred: 335, snapshot: nil)
        var parkedAway = bar(335).snapshot(at: 0)
        parkedAway.isVisible = false
        parkedAway.own.minX = -4000
        var fullScreen = parkedAway
        fullScreen.others = []
        for time in stride(from: 0.0, to: 20, by: 0.1) {
            XCTAssertNil(fit.update(parkedAway, at: time).width)
            XCTAssertNil(fit.update(fullScreen, at: time).width)
        }
    }

    func testChoosingAWidthAppliesAtOnceWithinTheRoom() {
        let bar = bar(200)
        var fit = StatusItemFit(preferred: 200, snapshot: bar.snapshot(at: 0))
        fit.choose(300, snapshot: bar.snapshot(at: 0))
        XCTAssertEqual(fit.width, 300)
        fit.choose(700, snapshot: bar.snapshot(at: 0))
        XCTAssertEqual(fit.width, 379)
    }
}
