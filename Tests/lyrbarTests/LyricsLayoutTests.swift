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

    func testLongLyricRowsWrapInsteadOfWidening() {
        let short = row("A short lyric")
        let long = row(String(repeating: "This lyric must wrap inside the panel. ", count: 12))

        let shortHeight = short.fit(width: 240)
        let longHeight = long.fit(width: 240)

        XCTAssertGreaterThan(longHeight, shortHeight * 2)
        for view in long.subviews {
            XCTAssertLessThanOrEqual(view.frame.maxX, 240.5)
        }
    }

    func testBecomingCurrentNeverChangesARowsHeight() {
        let line = row("I'm still standing where you left your coat, salt in the collar")
        let before = line.fit(width: 260)
        line.setCurrent(true, distance: 0, browsing: false, animated: false)
        XCTAssertEqual(line.fit(width: 260), before)
    }

    func testLyricTextHitResolvesToSeekButtonAtAnOffsetFrame() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let line = row("Clickable lyric")
        line.frame = NSRect(x: 20, y: 120, width: 240, height: 48)
        container.addSubview(line)

        XCTAssertTrue(line.hitTest(NSPoint(x: 30, y: 130)) === line)
        XCTAssertNil(line.hitTest(NSPoint(x: 30, y: 30)))
    }

    func testSongStartsAtTheTopAndThenKeepsTheCurrentLineAtOneHeight() {
        let list = LyricsListView(frame: NSRect(x: 0, y: 0, width: 400, height: 446))
        let song = (0..<30).map {
            LyricLine(timeMs: $0 * 1_000, text: $0 % 4 == 0
                ? "A much longer line that has to wrap onto a second row here" : "Short line")
        }
        func visible() -> NSRect { list.scrollView.contentView.bounds }
        func show() {
            list.showSynced(song, textSize: 23, alignment: .left)
            list.layoutSubtreeIfNeeded()
        }
        show()

        // Before the first line, and during the first ones, nothing moves.
        for index in [nil, 0, 1, 2] {
            list.setCurrent(index, animated: false)
            XCTAssertEqual(visible().minY, 0)
        }
        XCTAssertLessThan(list.rows[0].frame.minY, 12)
        for index in [8, 17, 29] {
            list.setCurrent(index, animated: false)
            XCTAssertEqual(list.rows[index].frame.midY - visible().minY, 446 * 0.38, accuracy: 1,
                           "line \(index)")
            XCTAssertEqual(visible().minX, 0)
        }
        // The same song again, and the next one, start over at the top.
        list.setCurrent(nil, animated: false)
        XCTAssertEqual(visible().minY, 0)
        list.setCurrent(29, animated: false)
        show()
        XCTAssertEqual(visible().minY, 0)
    }

    func testWithoutFollowingTheListOnlyMovesWhenAsked() {
        let list = LyricsListView(frame: NSRect(x: 0, y: 0, width: 400, height: 446))
        list.followsAutomatically = false
        list.showSynced((0..<30).map { LyricLine(timeMs: $0 * 1_000, text: "Line \($0)") },
                        textSize: 23, alignment: .left)
        list.layoutSubtreeIfNeeded()
        let start = list.scrollView.contentView.bounds.minY

        list.setCurrent(20, animated: false)
        XCTAssertEqual(list.scrollView.contentView.bounds.minY, start)
        list.resumeFollowing()
        XCTAssertGreaterThan(list.scrollView.contentView.bounds.minY, start + 200)
    }

    func testPanelKeepsItsSizeAcrossSongsAndStates() {
        let engine = LyricsEngine(client: SpotifyClient(auth: SpotifyAuth()))
        let controller = PlayerViewController(engine: engine)
        let panel = PlayerPanel(contentViewController: controller)
        XCTAssertEqual(panel.frame.size, PlayerTheme.panelSize)

        let long = String(repeating: "six feet under ", count: 20)
        for text in [long, "short", long] {
            controller.lyricsListForTesting.showSynced(
                [LyricLine(timeMs: 0, text: text)], textSize: 30, alignment: .center)
            panel.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(panel.frame.size, PlayerTheme.panelSize)
        }
        for state in [PlayerAccountState.needsClientID, .needsLogin, .authorizing, .ready] {
            controller.accountState = state
            controller.reload()
            panel.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(panel.frame.size, PlayerTheme.panelSize)
        }
    }

    func testPanelStaysOnScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1710, height: 1074)
        let size = PlayerTheme.panelSize
        let nearEdge = PlayerPanelPresenter.origin(
            for: size, below: NSRect(x: 1650, y: 1074, width: 50, height: 33), in: screen)
        XCTAssertEqual(nearEdge.x, 1710 - 400 - 8)
        let centered = PlayerPanelPresenter.origin(
            for: size, below: NSRect(x: 900, y: 1074, width: 300, height: 33), in: screen)
        XCTAssertEqual(centered.x, 850)
        XCTAssertLessThan(centered.y + size.height, 1074)
    }

    private func row(_ text: String) -> LyricRowView {
        LyricRowView(line: LyricLine(timeMs: 2_000, text: text), textSize: 15, alignment: .left)
    }
}
