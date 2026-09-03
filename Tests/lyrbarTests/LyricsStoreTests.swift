import XCTest
import SQLite3
@testable import lyrbar

final class LyricsStoreTests: XCTestCase {
    private var directory: URL!
    private var store: LyricsStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("lyrbar-store-tests-\(UUID().uuidString)",
                                    isDirectory: true)
        store = LyricsStore(databaseURL: directory.appendingPathComponent("lyrics.sqlite3"))
        XCTAssertNil(store.lastError)
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at: directory)
    }

    func testOffsetCanBeSavedBeforeLyricsAreFound() throws {
        try store.setOffsetReportingErrors("track", ms: 275)

        XCTAssertEqual(try store.offsetReportingErrors("track"), 275)
        XCTAssertTrue(try store.shouldFetchLyricsReportingErrors("track"))
    }

    func testNegativeResultSuppressesAutomaticRefreshUntilTTL() throws {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 180)
        try store.upsertReportingErrors(trackId: "track", query: query,
                                        candidates: [], selected: 0)

        XCTAssertFalse(try store.shouldFetchLyricsReportingErrors("track"))
        XCTAssertTrue(try store.shouldFetchLyricsReportingErrors("track", negativeTTL: -1))
    }

    func testNegativeCacheIsScopedToLookupProvider() throws {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 180)
        try store.upsertReportingErrors(trackId: "track", query: query,
                                        candidates: [], selected: 0,
                                        provider: .lrclib)

        XCTAssertFalse(try store.shouldFetchLyricsReportingErrors(
            "track", provider: .lrclib))
        XCTAssertTrue(try store.shouldFetchLyricsReportingErrors(
            "track", provider: .netease))
        XCTAssertTrue(try store.shouldFetchLyricsReportingErrors(
            "track", provider: .auto))
    }

    func testPositiveCacheOnlyServesCompatibleProvider() throws {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 180)
        let lrclib = LyricsResult(
            lines: [LyricLine(timeMs: 100, text: "Line")], plain: nil,
            source: "LRCLIB", label: "LRCLIB · Album",
            match: LyricsMatchMetadata(providerId: "42"))
        try store.upsertReportingErrors(trackId: "track", query: query,
                                        candidates: [lrclib], selected: 0,
                                        provider: .lrclib)

        XCTAssertNotNil(try store.entryReportingErrors(for: "track", provider: .lrclib))
        XCTAssertNotNil(try store.entryReportingErrors(for: "track", provider: .auto))
        XCTAssertNil(try store.entryReportingErrors(for: "track", provider: .netease))

        let netease = LyricsResult(
            lines: [LyricLine(timeMs: 100, text: "Other")], plain: nil,
            source: "NetEase", label: "NetEase · Album",
            match: LyricsMatchMetadata(providerId: "99"))
        try store.upsertReportingErrors(trackId: "track", query: query,
                                        candidates: [netease], selected: 0,
                                        provider: .netease)
        XCTAssertNil(try store.entryReportingErrors(for: "track", provider: .auto))
        XCTAssertNotNil(try store.entryReportingErrors(for: "track", provider: .netease))
    }

    func testSelectionIndexMapsThroughProviderFilteredCandidates() throws {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 180)
        func candidate(_ source: String, _ id: String) -> LyricsResult {
            LyricsResult(lines: [LyricLine(timeMs: 100, text: id)], plain: nil,
                         source: source, label: id,
                         match: LyricsMatchMetadata(providerId: id))
        }
        try store.upsertReportingErrors(
            trackId: "track", query: query,
            candidates: [candidate("LRCLIB", "lr"),
                         candidate("NetEase", "ne-a"),
                         candidate("NetEase", "ne-b")],
            selected: 0, provider: .auto)

        try store.setSelectedReportingErrors("track", index: 1,
                                             provider: .netease)

        let entry = try store.entryReportingErrors(for: "track", provider: .netease)
        XCTAssertEqual(entry?.selected, 1)
        XCTAssertEqual(entry?.candidates[1].label, "ne-b")
    }

    func testLegacyNegativeCacheIsRetriedForExplicitProviderPolicy() throws {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 180)
        try store.upsertReportingErrors(trackId: "track", query: query,
                                        candidates: [], selected: 0)

        XCTAssertFalse(try store.shouldFetchLyricsReportingErrors("track"))
        XCTAssertTrue(try store.shouldFetchLyricsReportingErrors(
            "track", provider: .auto))
    }

    func testLookupOrderingPrioritizesNeverAttemptedTracks() throws {
        try store.recordLookupAttemptReportingErrors("first")
        try store.recordLookupAttemptReportingErrors("second")

        let ordered = try store.orderedLookupTrackIDsReportingErrors(
            ["first", "never", "second"])

        XCTAssertEqual(ordered.first, "never")
        XCTAssertEqual(Set(ordered), Set(["first", "never", "second"]))
    }

    func testLibraryScanCursorPersistsAndClearsWithLibrary() throws {
        try store.setLibraryScanCursorReportingErrors(250, for: "liked")
        XCTAssertEqual(try store.libraryScanCursorReportingErrors(for: "liked"),
                       250)

        try store.clearAllReportingErrors()

        XCTAssertEqual(try store.libraryScanCursorReportingErrors(for: "liked"), 0)
    }

    func testReleasedSchemaMigratesUsableCountsAndRejectionAliases() throws {
        let url = directory.appendingPathComponent("legacy.sqlite3")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        let candidateJSON = #"[{"lines":[{"timeMs":100,"text":"Line"}],"source":"LRCLIB","label":"Old cache"}]"#
        let setup = """
            CREATE TABLE lyrics(
                track_id TEXT PRIMARY KEY,
                title TEXT, artist TEXT, album TEXT, duration INTEGER,
                candidates TEXT NOT NULL,
                selected INTEGER NOT NULL DEFAULT 0,
                offset_ms INTEGER NOT NULL DEFAULT 0,
                updated_at REAL NOT NULL
            );
            CREATE TABLE rejected(
                track_id TEXT NOT NULL,
                fingerprint TEXT NOT NULL,
                PRIMARY KEY(track_id, fingerprint)
            );
            INSERT INTO lyrics VALUES(
                'usable','Song','Artist','Album',180,'\(candidateJSON)',0,0,1
            );
            INSERT INTO lyrics VALUES(
                'rejected','Song','Artist','Album',180,'\(candidateJSON)',0,0,1
            );
            INSERT INTO rejected VALUES('rejected','LRCLIB#1#Line');
            """
        XCTAssertEqual(sqlite3_exec(database, setup, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(database), SQLITE_OK)

        let migrated = LyricsStore(databaseURL: url)

        XCTAssertNil(migrated.lastError)
        XCTAssertEqual(migrated.trackCount(), 1)
        XCTAssertNotNil(try migrated.entryReportingErrors(
            for: "usable", provider: .lrclib))
        XCTAssertNil(try migrated.entryReportingErrors(
            for: "rejected", provider: .lrclib))
    }

    func testReleasedPlainRejectionStillSuppressesCandidate() throws {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 180)
        let candidate = LyricsResult(lines: [], plain: "Old plain lyrics",
                                     source: "LRCLIB", label: "LRCLIB · plain",
                                     match: LyricsMatchMetadata(providerId: "7"))
        try store.upsertReportingErrors(trackId: "track", query: query,
                                        candidates: [candidate], selected: 0,
                                        provider: .lrclib)
        try store.rejectReportingErrors("track", fingerprint: "LRCLIB#0#",
                                        candidate: nil)

        XCTAssertNil(try store.entryReportingErrors(for: "track", provider: .lrclib))
        XCTAssertEqual(try store.cacheStateReportingErrors(
            for: "track", provider: .lrclib), .allCandidatesRejected)
    }

    func testFilteredRefreshPreservesCandidateForLegacyRejectionRestore() throws {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 180)
        let candidate = LyricsResult(
            lines: [LyricLine(timeMs: 100, text: "Line")], plain: nil,
            source: "LRCLIB", label: "Old cache")
        try store.upsertReportingErrors(trackId: "track", query: query,
                                        candidates: [candidate], selected: 0,
                                        provider: .lrclib)
        let legacyFingerprint = candidate.legacyRejectionFingerprints.first!
        try store.rejectReportingErrors("track", fingerprint: legacyFingerprint,
                                        candidate: nil)

        try store.upsertReportingErrors(trackId: "track", query: query,
                                        candidates: [], selected: 0,
                                        provider: .lrclib)
        XCTAssertNil(try store.entryReportingErrors(for: "track", provider: .lrclib))

        _ = try store.restoreRejectedReportingErrors(
            "track", fingerprint: legacyFingerprint)
        XCTAssertEqual(try store.entryReportingErrors(
            for: "track", provider: .lrclib)?.candidates.first?.label,
                       "Old cache")
    }

    func testRejectedCandidateCanBeListedAndRestored() throws {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 180)
        let candidate = LyricsResult(
            lines: [LyricLine(timeMs: 100, text: "Line")], plain: nil,
            source: "LRCLIB", label: "LRCLIB · Album")
        try store.upsertReportingErrors(trackId: "track", query: query,
                                        candidates: [candidate], selected: 0)
        try store.rejectReportingErrors("track", fingerprint: candidate.fingerprint,
                                        candidate: candidate)

        XCTAssertNil(store.entry(for: "track"))
        XCTAssertEqual(store.rejectedMatches(for: "track").first?.label, candidate.label)

        let restored = try store.restoreRejectedReportingErrors(
            "track", fingerprint: candidate.fingerprint)
        XCTAssertEqual(restored?.fingerprint, candidate.fingerprint)
        XCTAssertEqual(store.entry(for: "track")?.candidates.first?.fingerprint,
                       candidate.fingerprint)
        XCTAssertTrue(store.rejectedMatches(for: "track").isEmpty)
    }

    func testRejectedCandidateCanCreateMissingCacheRowWhenRestored() throws {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 180)
        let candidate = LyricsResult(
            lines: [LyricLine(timeMs: 100, text: "Line")], plain: nil,
            source: "LRCLIB", label: "LRCLIB · exact")

        // A progressive first result can be rejected before the provider's
        // final response has created the normal cache row.
        try store.rejectReportingErrors("track", fingerprint: candidate.fingerprint,
                                        candidate: candidate)
        XCTAssertNil(store.entry(for: "track", provider: .lrclib))

        _ = try store.restoreRejectedReportingErrors(
            "track", fingerprint: candidate.fingerprint,
            fallbackQuery: query, provider: .lrclib)

        XCTAssertEqual(store.entry(for: "track", provider: .lrclib)?
            .candidates.first?.fingerprint, candidate.fingerprint)
        XCTAssertTrue(store.rejectedMatches(for: "track").isEmpty)
    }

    func testClearAllRemovesLyricsOffsetsAndRejections() throws {
        let query = TrackQuery(title: "Song", artist: "Artist", album: "Album",
                               durationSec: 180)
        let candidate = LyricsResult(lines: [], plain: "Text", source: "LRCLIB",
                                     label: "LRCLIB · Album")
        try store.upsertReportingErrors(trackId: "track", query: query,
                                        candidates: [candidate], selected: 0)
        try store.setOffsetReportingErrors("track", ms: 100)
        try store.rejectReportingErrors("track", fingerprint: candidate.fingerprint,
                                        candidate: candidate)

        try store.clearAllReportingErrors()

        XCTAssertEqual(store.trackCount(), 0)
        XCTAssertEqual(store.offset("track"), 0)
        XCTAssertTrue(store.rejectedMatches().isEmpty)
    }
}
