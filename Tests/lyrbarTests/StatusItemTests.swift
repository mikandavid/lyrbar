import AppKit
import XCTest
@testable import lyrbar

@MainActor
final class StatusItemTests: XCTestCase {
    func testDraggingTheLeftEdgeKeepsTheGrabPoint() {
        XCTAssertEqual(StatusResizeGrip.width(pointer: 1065, itemMaxX: 1365, grabOffset: 5, room: nil), 305)
        XCTAssertEqual(StatusResizeGrip.width(pointer: 1360, itemMaxX: 1365, grabOffset: 0, room: nil),
                       CGFloat(Settings.widthRange.lowerBound))
        XCTAssertEqual(StatusResizeGrip.width(pointer: 0, itemMaxX: 1365, grabOffset: 0, room: 379), 379)
    }

    func testPanStartsLateArrivesEarlyAndResumesMidway() {
        func progress(_ elapsed: Double) -> Double {
            StatusLineTiming(elapsed: elapsed, duration: 4, isPlaying: true).progress
        }
        XCTAssertEqual(progress(0.3), 0)
        XCTAssertEqual(progress(3.9), 1)
        XCTAssertEqual(progress(2.12), 0.5, accuracy: 0.05)
    }

    func testShortLinesAreCenteredAndLongLinesStartAtTheLeft() {
        let view = StatusLineView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        view.show("Hold on", timing: nil, dimmed: false, animated: false)
        XCTAssertFalse(view.isOverflowing)
        XCTAssertEqual(view.labelFrameForTesting.midX, 100, accuracy: 1)

        view.show(String(repeating: "Harbour lights ", count: 8), timing: nil,
                  dimmed: false, animated: false)
        XCTAssertTrue(view.isOverflowing)
        XCTAssertEqual(view.labelFrameForTesting.minX, 0)
    }
}
