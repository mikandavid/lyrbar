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
        XCTAssertLessThanOrEqual(long.fittingSize.width,
                                 LyricsPopoverController.standardContentSize.width)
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

    func testPopoverKeepsLongLyricsInsideVisibleWidthAcrossSongChanges() throws {
        let engine = LyricsEngine(client: SpotifyClient(auth: SpotifyAuth()))
        let controller = LyricsPopoverController(engine: engine)
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(LyricsPopoverController.standardContentSize)
        controller.updateUpNext(UpNext(
            title: "Takedown",
            artist: "HUNTR/X, EJAE, AUDREY NUNA, REI AMI, KPop Demon Hunters Cast"))
        controller.replaceSyncedLyricsForTesting([
            LyricLine(
                timeMs: 0,
                text: "I got you on my radar, soon you're gonna be with me six feet under"),
            LyricLine(timeMs: 1_000, text: "A short lyric"),
        ])
        layout(window)

        XCTAssertEqual(controller.view.frame.width,
                       LyricsPopoverController.standardContentSize.width,
                       accuracy: 0.5)
        assertLyricsAreHorizontallyBounded(in: controller)
        let longHeight = try XCTUnwrap(controller.lyricsRowsForTesting.first).frame.height
        XCTAssertGreaterThan(longHeight, 30)

        controller.replaceSyncedLyricsForTesting([
            LyricLine(timeMs: 0, text: "The next song has loaded"),
        ])
        layout(window)

        XCTAssertEqual(controller.lyricsRowsForTesting.count, 1)
        assertLyricsAreHorizontallyBounded(in: controller)
        XCTAssertEqual(controller.lyricsScrollViewForTesting.contentView.bounds.origin.x,
                       0, accuracy: 0.5)
    }

    private func layout(_ window: NSWindow) {
        // The lyric row updates its preferred wrapping width during the first
        // pass, so exercise the follow-up intrinsic-height pass as AppKit does.
        window.contentView?.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func assertLyricsAreHorizontallyBounded(
        in controller: LyricsPopoverController,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let scroll = controller.lyricsScrollViewForTesting
        let clipWidth = scroll.contentView.bounds.width
        let document = scroll.documentView
        XCTAssertNotNil(document, file: file, line: line)
        XCTAssertLessThanOrEqual(document?.frame.width ?? .infinity,
                                 clipWidth + 0.5, file: file, line: line)

        for row in controller.lyricsRowsForTesting {
            XCTAssertLessThanOrEqual(row.frame.width, clipWidth + 0.5,
                                     file: file, line: line)
            let label = row.subviews.compactMap { $0 as? NSTextField }.first
            XCTAssertNotNil(label, file: file, line: line)
            XCTAssertGreaterThanOrEqual(label?.frame.minX ?? -.infinity,
                                        row.bounds.minX - 0.5, file: file, line: line)
            XCTAssertLessThanOrEqual(label?.frame.maxX ?? .infinity,
                                     row.bounds.maxX + 0.5, file: file, line: line)
        }
    }
}
