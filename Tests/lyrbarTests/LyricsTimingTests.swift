import XCTest
@testable import lyrbar

final class LyricsTimingTests: XCTestCase {
    private let lines = [
        LyricLine(timeMs: 1_000, text: "one"),
        LyricLine(timeMs: 2_000, text: "two"),
        LyricLine(timeMs: 4_000, text: "three"),
    ]

    func testCurrentLineUsesLatestTimestampAtOrBeforePosition() {
        XCTAssertNil(LyricsTiming.currentLineIndex(at: 999, in: lines))
        XCTAssertEqual(LyricsTiming.currentLineIndex(at: 1_000, in: lines), 0)
        XCTAssertEqual(LyricsTiming.currentLineIndex(at: 3_999, in: lines), 1)
        XCTAssertEqual(LyricsTiming.currentLineIndex(at: 9_000, in: lines), 2)
    }

    func testSeekPositionAppliesGlobalAndSongOffsetTogether() {
        XCTAssertEqual(
            LyricsTiming.playbackPosition(forLyricAt: 10_000, effectiveOffsetMs: 750),
            9_250
        )
        XCTAssertEqual(
            LyricsTiming.playbackPosition(forLyricAt: 10_000, effectiveOffsetMs: -500),
            10_500
        )
    }

    func testSeekPositionNeverBecomesNegative() {
        XCTAssertEqual(
            LyricsTiming.playbackPosition(forLyricAt: 100, effectiveOffsetMs: 500),
            0
        )
    }

    func testSeekPositionCanClampToTrackDuration() {
        XCTAssertEqual(
            LyricsTiming.playbackPosition(
                forLyricAt: 10_000,
                effectiveOffsetMs: -1_000,
                durationMs: 10_500
            ),
            10_500
        )
    }
}
