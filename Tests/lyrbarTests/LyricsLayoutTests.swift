import AppKit
import XCTest
@testable import lyrbar

@MainActor
final class LyricsLayoutTests: XCTestCase {
    func testEverySettingsToolbarTabHasAVisibleLabelAndIcon() throws {
        let settings = PreferencesController()
        let tabs = try XCTUnwrap(
            settings.window?.contentViewController as? NSTabViewController)

        XCTAssertEqual(tabs.tabViewItems.count, PreferencesSection.allCases.count)
        for item in tabs.tabViewItems {
            XCTAssertFalse(item.label.isEmpty)
            XCTAssertNotNil(item.image, "Missing icon for \(item.label)")
        }
    }

    func testLongLyricRowsWrapVerticallyWithoutRequestingDocumentWidth() {
        let short = LyricRowView(
            line: LyricLine(timeMs: 0, text: "A short lyric"),
            textSize: 15,
            alignment: .center)
        let long = LyricRowView(
            line: LyricLine(
                timeMs: 1_000,
                text: String(repeating: "This lyric must wrap inside the popover width. ",
                             count: 12)),
            textSize: 15,
            alignment: .center)

        short.frame.size.width = 240
        long.frame.size.width = 240

        XCTAssertEqual(long.intrinsicContentSize.width, NSView.noIntrinsicMetric)
        XCTAssertGreaterThan(long.intrinsicContentSize.height,
                             short.intrinsicContentSize.height * 2)
    }

    func testLyricLabelHitResolvesToSeekButtonAtAnOffsetFrame() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let row = LyricRowView(
            line: LyricLine(timeMs: 2_000, text: "Clickable lyric"),
            textSize: 15,
            alignment: .center)
        row.translatesAutoresizingMaskIntoConstraints = true
        row.frame = NSRect(x: 20, y: 120, width: 240, height: 48)
        container.addSubview(row)
        container.layoutSubtreeIfNeeded()

        XCTAssertTrue(row.hitTest(NSPoint(x: 30, y: 130)) === row)
        XCTAssertNil(row.hitTest(NSPoint(x: 30, y: 30)))
    }
}
