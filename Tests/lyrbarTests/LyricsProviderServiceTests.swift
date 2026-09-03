import XCTest
@testable import lyrbar

final class LyricsProviderServiceTests: XCTestCase {
    func testPlainCandidatesHaveDistinctStableFingerprints() {
        let first = LyricsResult(lines: [], plain: "First version", source: "LRCLIB",
                                 label: "one",
                                 match: LyricsMatchMetadata(providerId: "1"))
        let second = LyricsResult(lines: [], plain: "Second version", source: "LRCLIB",
                                  label: "two",
                                  match: LyricsMatchMetadata(providerId: "2"))

        XCTAssertNotEqual(first.fingerprint, second.fingerprint)
        XCTAssertEqual(first.fingerprint, first.fingerprint)
    }

    func testProviderIdentitySurvivesProviderTextCorrections() {
        let original = LyricsResult(
            lines: [LyricLine(timeMs: 1_000, text: "Original")],
            plain: "Original", source: "LRCLIB", label: "original",
            match: LyricsMatchMetadata(providerId: "42"))
        let corrected = LyricsResult(
            lines: [LyricLine(timeMs: 1_250, text: "Corrected")],
            plain: "Corrected", source: "LRCLIB", label: "corrected",
            match: LyricsMatchMetadata(providerId: "42"))
        let otherSource = LyricsResult(
            lines: corrected.lines, plain: corrected.plain,
            source: "NetEase", label: "corrected",
            match: LyricsMatchMetadata(providerId: "42"))

        XCTAssertEqual(original.fingerprint, corrected.fingerprint)
        XCTAssertNotEqual(original.fingerprint, otherSource.fingerprint)
    }

    func testContentIdentityIncludesAllSyncedLinesAndTimestamps() {
        let lines = [
            LyricLine(timeMs: 0, text: "one"),
            LyricLine(timeMs: 1_000, text: "two"),
            LyricLine(timeMs: 2_000, text: "three"),
            LyricLine(timeMs: 3_000, text: "four"),
        ]
        let original = LyricsResult(lines: lines, plain: "all words",
                                    source: "test", label: "original")
        let relabelled = LyricsResult(lines: lines, plain: "all words",
                                      source: "test", label: "new UI label",
                                      matchScore: 0.99)
        var textChanged = lines
        textChanged[3].text = "changed after the old three-line prefix"
        var timestampChanged = lines
        timestampChanged[3].timeMs = 3_001

        XCTAssertEqual(original.fingerprint, relabelled.fingerprint)
        XCTAssertNotEqual(
            original.fingerprint,
            LyricsResult(lines: textChanged, plain: "all words",
                         source: "test", label: "text changed").fingerprint)
        XCTAssertNotEqual(
            original.fingerprint,
            LyricsResult(lines: timestampChanged, plain: "all words",
                         source: "test", label: "timestamp changed").fingerprint)
    }

    func testContentIdentityIncludesFullPlainLyrics() {
        let sharedPrefix = String(repeating: "a", count: 300)
        let first = LyricsResult(lines: [], plain: sharedPrefix + " first",
                                 source: "test", label: "first")
        let second = LyricsResult(lines: [], plain: sharedPrefix + " second",
                                  source: "test", label: "second")

        XCTAssertNotEqual(first.fingerprint, second.fingerprint)
    }

    func testLegacyRejectionAliasesMatchReleasedFingerprints() {
        let plain = LyricsResult(lines: [], plain: "Words", source: "LRCLIB",
                                 label: "plain")
        let synced = LyricsResult(
            lines: [
                LyricLine(timeMs: 0, text: "one"),
                LyricLine(timeMs: 1_000, text: "two"),
                LyricLine(timeMs: 2_000, text: "three"),
                LyricLine(timeMs: 3_000, text: "four"),
            ],
            plain: nil, source: "NetEase", label: "synced")

        XCTAssertTrue(plain.isRejected(by: ["LRCLIB#0#"]))
        XCTAssertTrue(synced.isRejected(by: ["NetEase#4#one|two|three"]))
        XCTAssertTrue(plain.isRejected(by: [plain.fingerprint]))
        XCTAssertFalse(plain.isRejected(by: ["LRCLIB#1#Words"]))
    }

    func testCrossProviderRankingUsesMetadataAndDuration() {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 200)
        let weak = LyricsResult(
            lines: [LyricLine(timeMs: 0, text: "Lyrics")], plain: nil,
            source: "LRCLIB", label: "LRCLIB · Other",
            match: LyricsMatchMetadata(title: "Song", artist: "Artist",
                                       album: "Other", durationSec: 420))
        let strong = LyricsResult(
            lines: [LyricLine(timeMs: 0, text: "Different lyrics")], plain: nil,
            source: "NetEase", label: "NetEase · Album",
            match: LyricsMatchMetadata(title: "Song", artist: "Artist",
                                       album: "Album", durationSec: 200))

        let ranked = LyricsService.merge([weak], [strong], for: query,
                                         filterScriptMismatch: false)

        XCTAssertEqual(ranked.first?.source, "NetEase")
        XCTAssertGreaterThan(ranked[0].matchScore ?? 0, ranked[1].matchScore ?? 0)
    }

    func testRankingTieBreakIsIndependentOfInputOrder() {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 200)
        let a = LyricsResult(lines: [LyricLine(timeMs: 0, text: "A")], plain: nil,
                             source: "LRCLIB", label: "A")
        let b = LyricsResult(lines: [LyricLine(timeMs: 0, text: "B")], plain: nil,
                             source: "LRCLIB", label: "B")

        XCTAssertEqual(
            LyricsService.merge([b, a], [], for: query,
                                filterScriptMismatch: false).map(\.label),
            ["A", "B"]
        )
    }

    func testLyricsResultDecodesCacheWrittenBeforeMatchMetadata() throws {
        let json = #"{"lines":[{"timeMs":0,"text":"Line"}],"plain":null,"source":"LRCLIB","label":"Old cache"}"#

        let result = try JSONDecoder().decode(LyricsResult.self, from: Data(json.utf8))

        XCTAssertNil(result.match)
        XCTAssertNil(result.matchScore)
        XCTAssertEqual(result.lines.first?.text, "Line")
    }
}
