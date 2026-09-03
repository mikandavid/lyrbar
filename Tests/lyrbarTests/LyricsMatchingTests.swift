import XCTest
@testable import lyrbar

final class LyricsMatchingTests: XCTestCase {
    func testArtistMatchRejectsMissingMetadata() {
        XCTAssertEqual(artistMatch("", "Massive Attack"), 0)
        XCTAssertEqual(artistMatch("Massive Attack", "   "), 0)
    }

    func testArtistMatchAllowsFeaturedArtists() {
        XCTAssertGreaterThanOrEqual(
            artistMatch("Massive Attack feat. Elizabeth Fraser", "Massive Attack"),
            0.9
        )
    }

    func testArtistMatchRejectsSubstringFalsePositive() {
        XCTAssertLessThan(
            artistMatch("Queen", "Queens of the Stone Age"),
            0.3
        )
    }

    func testArtistMatchAllowsReorderedCollaboratorsAndFeatForms() {
        XCTAssertEqual(
            artistMatch("Beyoncé feat. Jay-Z", "JAY Z & Beyonce"),
            1,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            artistMatch("Beyoncé featuring Jay-Z", "Jay-Z ft. Beyonce"),
            1,
            accuracy: 0.000_001
        )
    }

    func testScriptMismatchRejectsUnrelatedCJKLyrics() {
        let result = LyricsResult(
            lines: [LyricLine(timeMs: 0, text: "这是一个完全不同的歌词")],
            plain: nil,
            source: "test",
            label: "test"
        )
        let query = TrackQuery(title: "Teardrop", artist: "Massive Attack", album: "Mezzanine", durationSec: 330)

        XCTAssertTrue(isScriptMismatch(result, query: query))
    }

    func testScriptMismatchAllowsCJKTrackMetadata() {
        let result = LyricsResult(
            lines: [LyricLine(timeMs: 0, text: "夜空中最亮的星")],
            plain: nil,
            source: "test",
            label: "test"
        )
        let query = TrackQuery(title: "夜空中最亮的星", artist: "逃跑计划", album: "世界", durationSec: 252)

        XCTAssertFalse(isScriptMismatch(result, query: query))
    }
}
