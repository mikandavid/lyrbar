import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum LyricsStoreError: LocalizedError {
    case unavailable(String)
    case sqlite(operation: String, code: Int32, message: String)
    case encoding(String)
    case decoding(String)
    case cleanupIncomplete(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message):
            return "Lyrics library is unavailable: \(message)"
        case .sqlite(let operation, let code, let message):
            return "Lyrics library \(operation) failed (SQLite \(code)): \(message)"
        case .encoding(let message):
            return "Could not encode lyrics for storage: \(message)"
        case .decoding(let message):
            return "Could not read cached lyrics: \(message)"
        case .cleanupIncomplete(let message):
            return "Local lyrics were deleted, but storage cleanup was incomplete: \(message)"
        }
    }
}

/// Persistent, long-term lyrics cache backed by SQLite. All database access is
/// serialized on a private queue so polling, prefetch, and imports can safely
/// share one connection.
final class LyricsStore {
    static let shared = LyricsStore()

    struct Entry {
        var candidates: [LyricsResult]
        var selected: Int
        var offsetMs: Int
    }

    struct RejectedMatch {
        var trackId: String
        var fingerprint: String
        var label: String?
        var source: String?
        var rejectedAt: Date?
        var candidate: LyricsResult?
    }

    enum CacheState: Equatable {
        case missing
        case lyrics
        case negativeFresh(retryAfter: Date)
        case negativeExpired
        case allCandidatesRejected
    }

    /// Avoid repeatedly sending metadata for known misses. Manual reload can
    /// still bypass this policy.
    static let negativeResultTTL: TimeInterval = 6 * 60 * 60

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.lyrbar.store")
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private(set) var databaseURL: URL
    private var latestError: LyricsStoreError?

    var lastError: LyricsStoreError? { queue.sync { latestError } }

    private convenience init() {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/lyrbar", isDirectory: true)
        self.init(databaseURL: directory.appendingPathComponent("lyrics.sqlite3"))
    }

    /// Injectable location keeps persistence behavior testable without touching
    /// a user's real cache. Production uses the private convenience initializer.
    init(databaseURL: URL) {
        self.databaseURL = databaseURL
        let directory = databaseURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory,
                                                    withIntermediateDirectories: true)
        } catch {
            latestError = .unavailable(error.localizedDescription)
            return
        }

        openDatabase()
        // A damaged file would otherwise disable the library for good. Keep it
        // under another name and start a new one.
        if case .sqlite(_, let code, _)? = latestError,
           [SQLITE_NOTADB, SQLITE_CORRUPT].contains(code & 0xff) {
            if db != nil { sqlite3_close(db); db = nil }
            let stamp = Int(Date().timeIntervalSince1970)
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.moveItem(
                    atPath: databaseURL.path + suffix,
                    toPath: databaseURL.path + ".damaged-\(stamp)" + suffix)
            }
            latestError = nil
            openDatabase()
        }
    }

    private func openDatabase() {
        let openCode = sqlite3_open_v2(databaseURL.path, &db,
                                       SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                                       nil)
        guard openCode == SQLITE_OK else {
            latestError = .sqlite(operation: "open", code: openCode,
                                  message: sqliteMessage())
            if db != nil { sqlite3_close(db); db = nil }
            return
        }

        do {
            try execute("PRAGMA journal_mode=WAL;", operation: "enable WAL")
            try execute("PRAGMA foreign_keys=ON;", operation: "enable foreign keys")
            try execute("PRAGMA busy_timeout=3000;", operation: "set busy timeout")
            try execute("""
                CREATE TABLE IF NOT EXISTS lyrics(
                    track_id TEXT PRIMARY KEY,
                    title TEXT, artist TEXT, album TEXT, duration INTEGER,
                    candidates TEXT NOT NULL,
                    selected INTEGER NOT NULL DEFAULT 0,
                    offset_ms INTEGER NOT NULL DEFAULT 0,
                    lookup_kind TEXT,
                    has_usable_lyrics INTEGER NOT NULL DEFAULT 0,
                    updated_at REAL NOT NULL
                );
                """, operation: "create lyrics table")
            try execute("""
                CREATE TABLE IF NOT EXISTS rejected(
                    track_id TEXT NOT NULL,
                    fingerprint TEXT NOT NULL,
                    label TEXT,
                    source TEXT,
                    candidate_json TEXT,
                    rejected_at REAL,
                    PRIMARY KEY(track_id, fingerprint)
                );
                """, operation: "create rejected table")
            try execute("""
                CREATE TABLE IF NOT EXISTS lookup_attempts(
                    track_id TEXT PRIMARY KEY,
                    attempted_at REAL NOT NULL
                );
                """, operation: "create lookup-attempt table")
            try execute("""
                CREATE TABLE IF NOT EXISTS library_scan_state(
                    source_key TEXT PRIMARY KEY,
                    cursor INTEGER NOT NULL
                );
                """, operation: "create library scan-state table")
            try ensureColumn(table: "lyrics", column: "offset_ms",
                             definition: "INTEGER NOT NULL DEFAULT 0")
            try ensureColumn(table: "lyrics", column: "lookup_kind", definition: "TEXT")
            try ensureColumn(
                table: "lyrics", column: "has_usable_lyrics",
                definition: "INTEGER NOT NULL DEFAULT -1")
            try ensureColumn(table: "rejected", column: "label", definition: "TEXT")
            try ensureColumn(table: "rejected", column: "source", definition: "TEXT")
            try ensureColumn(table: "rejected", column: "candidate_json", definition: "TEXT")
            try ensureColumn(table: "rejected", column: "rejected_at", definition: "REAL")
            try rebuildUsableLyricsFlags()
        } catch let error as LyricsStoreError {
            latestError = error
        } catch {
            latestError = .unavailable(error.localizedDescription)
        }
    }

    deinit {
        if db != nil { sqlite3_close(db) }
    }

    // MARK: Reads

    func entry(for trackId: String, provider: LyricsProviderKind? = nil) -> Entry? {
        try? entryReportingErrors(for: trackId, provider: provider)
    }

    func entryReportingErrors(for trackId: String,
                              provider: LyricsProviderKind? = nil) throws -> Entry? {
        try queue.sync {
            let row = try rawRow(trackId)
            guard let row else { return nil }
            let rejected = try rejectedSet(trackId)
            let filtered = usableCandidates(in: row, provider: provider,
                                            rejected: rejected)
            guard !filtered.isEmpty else { return nil }
            let selectedFingerprint = row.candidates.indices.contains(row.selected)
                ? row.candidates[row.selected].fingerprint : nil
            let selected = selectedFingerprint.flatMap { fingerprint in
                filtered.firstIndex { $0.fingerprint == fingerprint }
            } ?? 0
            return Entry(candidates: filtered,
                         selected: selected,
                         offsetMs: row.offsetMs)
        }
    }

    /// The saved per-song lyric offset (0 if none stored yet).
    func offset(_ trackId: String) -> Int {
        (try? offsetReportingErrors(trackId)) ?? 0
    }

    func offsetReportingErrors(_ trackId: String) throws -> Int {
        try queue.sync {
            let statement = try prepare("SELECT offset_ms FROM lyrics WHERE track_id=?;",
                                        operation: "read timing offset")
            defer { sqlite3_finalize(statement) }
            try bind(trackId, to: statement, at: 1, operation: "read timing offset")
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return 0 }
            guard code == SQLITE_ROW else { throw sqliteError("read timing offset", code) }
            return Int(sqlite3_column_int(statement, 0))
        }
    }

    func hasLyrics(_ trackId: String, provider: LyricsProviderKind? = nil) -> Bool {
        entry(for: trackId, provider: provider) != nil
    }

    func cacheState(for trackId: String,
                    provider: LyricsProviderKind? = nil,
                    negativeTTL: TimeInterval = LyricsStore.negativeResultTTL) -> CacheState {
        (try? cacheStateReportingErrors(for: trackId, provider: provider,
                                        negativeTTL: negativeTTL)) ?? .missing
    }

    func cacheStateReportingErrors(
        for trackId: String,
        provider: LyricsProviderKind? = nil,
        negativeTTL: TimeInterval = LyricsStore.negativeResultTTL
    ) throws -> CacheState {
        try queue.sync {
            guard let row = try rawRow(trackId) else { return .missing }
            if !row.candidates.isEmpty {
                let rejected = try rejectedSet(trackId)
                let sourceCompatible = candidates(in: row, compatibleWith: provider)
                guard !sourceCompatible.isEmpty else { return .missing }
                return sourceCompatible.contains { !$0.isRejected(by: rejected) }
                    ? .lyrics : .allCandidatesRejected
            }
            // Offset-only placeholder rows use zero so they never suppress a lookup.
            guard row.updatedAt > 0 else { return .missing }
            // A miss only says something about the lookup policy that produced
            // it. Legacy misses have no policy and are deliberately retried.
            if let provider, row.lookupKind != provider.rawValue { return .missing }
            let refreshDate = Date(timeIntervalSince1970: row.updatedAt + negativeTTL)
            return refreshDate > Date() ? .negativeFresh(retryAfter: refreshDate)
                : .negativeExpired
        }
    }

    func shouldFetchLyrics(_ trackId: String,
                           provider: LyricsProviderKind? = nil,
                           negativeTTL: TimeInterval = LyricsStore.negativeResultTTL) -> Bool {
        (try? shouldFetchLyricsReportingErrors(trackId, provider: provider,
                                               negativeTTL: negativeTTL)) ?? true
    }

    func shouldFetchLyricsReportingErrors(
        _ trackId: String,
        provider: LyricsProviderKind? = nil,
        negativeTTL: TimeInterval = LyricsStore.negativeResultTTL
    ) throws -> Bool {
        switch try cacheStateReportingErrors(for: trackId, provider: provider,
                                             negativeTTL: negativeTTL) {
        case .missing, .negativeExpired, .allCandidatesRejected: return true
        case .lyrics, .negativeFresh: return false
        }
    }

    func rejected(_ trackId: String) -> Set<String> {
        (try? rejectedReportingErrors(trackId)) ?? []
    }

    func rejectedReportingErrors(_ trackId: String) throws -> Set<String> {
        try queue.sync { try rejectedSet(trackId) }
    }

    func rejectedMatches(for trackId: String? = nil) -> [RejectedMatch] {
        (try? rejectedMatchesReportingErrors(for: trackId)) ?? []
    }

    func rejectedMatchesReportingErrors(for trackId: String? = nil) throws -> [RejectedMatch] {
        try queue.sync { try rejectedMatchesUnlocked(for: trackId) }
    }

    func trackCount() -> Int {
        (try? queue.sync {
            let statement = try prepare(
                "SELECT COUNT(*) FROM lyrics WHERE has_usable_lyrics=1;",
                                        operation: "count cached tracks")
            defer { sqlite3_finalize(statement) }
            let code = sqlite3_step(statement)
            guard code == SQLITE_ROW else { throw sqliteError("count cached tracks", code) }
            return Int(sqlite3_column_int64(statement, 0))
        }) ?? 0
    }

    /// Stable retry ordering for bounded imports. Tracks that have never been
    /// attempted come first; previous failures rotate behind them by age.
    func orderedLookupTrackIDsReportingErrors(_ trackIds: [String]) throws -> [String] {
        try queue.sync {
            let statement = try prepare(
                "SELECT track_id,attempted_at FROM lookup_attempts;",
                operation: "read lookup attempts")
            defer { sqlite3_finalize(statement) }
            var attempts: [String: TimeInterval] = [:]
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw sqliteError("read lookup attempts", code) }
                if let id = columnText(statement, 0) {
                    attempts[id] = sqlite3_column_double(statement, 1)
                }
            }
            return trackIds.enumerated().sorted { lhs, rhs in
                let left = attempts[lhs.element]
                let right = attempts[rhs.element]
                switch (left, right) {
                case (nil, nil): return lhs.offset < rhs.offset
                case (nil, _): return true
                case (_, nil): return false
                case let (left?, right?):
                    if left != right { return left < right }
                    return lhs.offset < rhs.offset
                }
            }.map(\.element)
        }
    }

    func recordLookupAttemptReportingErrors(_ trackId: String) throws {
        try queue.sync {
            let statement = try prepare("""
                INSERT INTO lookup_attempts(track_id,attempted_at) VALUES(?,?)
                ON CONFLICT(track_id) DO UPDATE SET attempted_at=excluded.attempted_at;
                """, operation: "record lookup attempt")
            defer { sqlite3_finalize(statement) }
            try bind(trackId, to: statement, at: 1, operation: "record lookup attempt")
            try bind(Date().timeIntervalSince1970, to: statement, at: 2,
                     operation: "record lookup attempt")
            try stepDone(statement, operation: "record lookup attempt")
        }
    }

    func libraryScanCursorReportingErrors(for sourceKey: String) throws -> Int {
        try queue.sync {
            let statement = try prepare(
                "SELECT cursor FROM library_scan_state WHERE source_key=?;",
                operation: "read library scan cursor")
            defer { sqlite3_finalize(statement) }
            try bind(sourceKey, to: statement, at: 1,
                     operation: "read library scan cursor")
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return 0 }
            guard code == SQLITE_ROW else { throw sqliteError("read library scan cursor", code) }
            return max(0, Int(sqlite3_column_int64(statement, 0)))
        }
    }

    func setLibraryScanCursorReportingErrors(_ cursor: Int,
                                             for sourceKey: String) throws {
        try queue.sync { try writeLibraryScanCursor(cursor, for: sourceKey) }
    }

    func setLibraryScanCursorsReportingErrors(_ cursors: [String: Int]) throws {
        try queue.sync {
            try execute("BEGIN IMMEDIATE;", operation: "begin saving library scan cursors")
            do {
                for (sourceKey, cursor) in cursors {
                    try writeLibraryScanCursor(cursor, for: sourceKey)
                }
                try execute("COMMIT;", operation: "commit library scan cursors")
            } catch {
                try? execute("ROLLBACK;", operation: "roll back library scan cursors")
                throw error
            }
        }
    }

    func storageSizeBytes() -> Int64 {
        let manager = FileManager.default
        let urls = [databaseURL,
                    URL(fileURLWithPath: databaseURL.path + "-wal"),
                    URL(fileURLWithPath: databaseURL.path + "-shm")]
        return urls.reduce(0) { total, url in
            let size = (try? manager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return total + size
        }
    }

    // MARK: Writes

    func upsert(trackId: String, query: TrackQuery,
                candidates: [LyricsResult], selected: Int,
                provider: LyricsProviderKind? = nil) {
        try? upsertReportingErrors(trackId: trackId, query: query,
                                   candidates: candidates, selected: selected,
                                   provider: provider)
    }

    func upsertReportingErrors(trackId: String, query: TrackQuery,
                               candidates: [LyricsResult], selected: Int,
                               provider: LyricsProviderKind? = nil) throws {
        try queue.sync {
            let rejected = try rejectedSet(trackId)
            var storedCandidates = candidates
            // Released rejection rows did not retain candidate JSON for Undo.
            // Keep any rejected raw candidate already in the lyrics row so a
            // later filtered refresh cannot erase the only recoverable copy.
            if let existing = try rawRow(trackId) {
                for candidate in existing.candidates where candidate.isRejected(by: rejected) {
                    if !storedCandidates.contains(where: {
                        $0.fingerprint == candidate.fingerprint
                    }) {
                        storedCandidates.append(candidate)
                    }
                }
            }
            let json = try encode(storedCandidates)
            let hasUsableLyrics = storedCandidates.contains { !$0.isRejected(by: rejected) }
            let sql = """
                INSERT INTO lyrics(track_id,title,artist,album,duration,candidates,selected,lookup_kind,has_usable_lyrics,updated_at)
                VALUES(?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(track_id) DO UPDATE SET
                    title=excluded.title, artist=excluded.artist, album=excluded.album,
                    duration=excluded.duration, candidates=excluded.candidates,
                    selected=excluded.selected, lookup_kind=excluded.lookup_kind,
                    has_usable_lyrics=excluded.has_usable_lyrics,
                    updated_at=excluded.updated_at;
                """
            let statement = try prepare(sql, operation: "save lyrics")
            defer { sqlite3_finalize(statement) }
            try bind(trackId, to: statement, at: 1, operation: "save lyrics")
            try bind(query.title, to: statement, at: 2, operation: "save lyrics")
            try bind(query.artist, to: statement, at: 3, operation: "save lyrics")
            try bind(query.album, to: statement, at: 4, operation: "save lyrics")
            try bind(Int32(clamping: query.durationSec), to: statement, at: 5,
                     operation: "save lyrics")
            try bind(json, to: statement, at: 6, operation: "save lyrics")
            try bind(Int32(clamping: selected), to: statement, at: 7,
                     operation: "save lyrics")
            try bindOptional(provider?.rawValue, to: statement, at: 8,
                             operation: "save lyrics")
            try bind(Int32(hasUsableLyrics ? 1 : 0), to: statement, at: 9,
                     operation: "save lyrics")
            try bind(Date().timeIntervalSince1970, to: statement, at: 10,
                     operation: "save lyrics")
            try stepDone(statement, operation: "save lyrics")
        }
    }

    /// Records an empty lookup with a refresh timestamp, avoiding repeated
    /// provider requests until the negative-result TTL expires.
    func markNoLyrics(trackId: String, query: TrackQuery,
                      provider: LyricsProviderKind? = nil) {
        upsert(trackId: trackId, query: query, candidates: [], selected: 0,
               provider: provider)
    }

    func setSelected(_ trackId: String, index: Int,
                     provider: LyricsProviderKind? = nil) {
        try? setSelectedReportingErrors(trackId, index: index, provider: provider)
    }

    func setSelectedReportingErrors(_ trackId: String, index: Int,
                                    provider: LyricsProviderKind? = nil) throws {
        try queue.sync {
            let rawIndex: Int
            if let row = try rawRow(trackId) {
                let rejected = try rejectedSet(trackId)
                let filtered = usableCandidates(in: row, provider: provider,
                                                rejected: rejected)
                if filtered.indices.contains(index),
                   let rawCandidateIndex = row.candidates.firstIndex(where: {
                       $0.fingerprint == filtered[index].fingerprint
                   }) {
                    rawIndex = rawCandidateIndex
                } else {
                    rawIndex = max(0, index)
                }
            } else {
                rawIndex = max(0, index)
            }
            let statement = try prepare("UPDATE lyrics SET selected=? WHERE track_id=?;",
                                        operation: "select lyric match")
            defer { sqlite3_finalize(statement) }
            try bind(Int32(clamping: rawIndex), to: statement, at: 1,
                     operation: "select lyric match")
            try bind(trackId, to: statement, at: 2, operation: "select lyric match")
            try stepDone(statement, operation: "select lyric match")
        }
    }

    /// Persists timing even before lyrics exist by creating an offset-only row.
    /// Its zero `updated_at` is not treated as a negative lookup.
    func setOffset(_ trackId: String, ms: Int) {
        try? setOffsetReportingErrors(trackId, ms: ms)
    }

    func setOffsetReportingErrors(_ trackId: String, ms: Int) throws {
        try queue.sync {
            let sql = """
                INSERT INTO lyrics(track_id,title,artist,album,duration,candidates,selected,offset_ms,updated_at)
                VALUES(?,'','','',0,'[]',0,?,0)
                ON CONFLICT(track_id) DO UPDATE SET offset_ms=excluded.offset_ms;
                """
            let statement = try prepare(sql, operation: "save timing offset")
            defer { sqlite3_finalize(statement) }
            try bind(trackId, to: statement, at: 1, operation: "save timing offset")
            try bind(Int32(clamping: ms), to: statement, at: 2,
                     operation: "save timing offset")
            try stepDone(statement, operation: "save timing offset")
        }
    }

    /// Legacy fingerprint-only rejection. Prefer the candidate overload so Undo
    /// can restore lyrics even if an older caller rewrites its candidate array.
    func reject(_ trackId: String, fingerprint: String) {
        try? rejectReportingErrors(trackId, fingerprint: fingerprint, candidate: nil)
    }

    func reject(_ trackId: String, candidate: LyricsResult) {
        try? rejectReportingErrors(trackId, fingerprint: candidate.fingerprint,
                                   candidate: candidate)
    }

    func rejectReportingErrors(_ trackId: String, fingerprint: String,
                               candidate: LyricsResult?) throws {
        try queue.sync {
            try execute("BEGIN IMMEDIATE;", operation: "begin rejecting lyric match")
            do {
                let candidateJSON = try candidate.map(encode)
                let sql = """
                    INSERT INTO rejected(track_id,fingerprint,label,source,candidate_json,rejected_at)
                    VALUES(?,?,?,?,?,?)
                    ON CONFLICT(track_id,fingerprint) DO UPDATE SET
                        label=COALESCE(excluded.label,rejected.label),
                        source=COALESCE(excluded.source,rejected.source),
                        candidate_json=COALESCE(excluded.candidate_json,rejected.candidate_json),
                        rejected_at=excluded.rejected_at;
                    """
                let statement = try prepare(sql, operation: "reject lyric match")
                defer { sqlite3_finalize(statement) }
                try bind(trackId, to: statement, at: 1, operation: "reject lyric match")
                try bind(fingerprint, to: statement, at: 2, operation: "reject lyric match")
                try bindOptional(candidate?.label, to: statement, at: 3,
                                 operation: "reject lyric match")
                try bindOptional(candidate?.source, to: statement, at: 4,
                                 operation: "reject lyric match")
                try bindOptional(candidateJSON, to: statement, at: 5,
                                 operation: "reject lyric match")
                try bind(Date().timeIntervalSince1970, to: statement, at: 6,
                         operation: "reject lyric match")
                try stepDone(statement, operation: "reject lyric match")
                try updateUsableLyricsFlag(trackId)
                try execute("COMMIT;", operation: "commit rejecting lyric match")
            } catch {
                try? execute("ROLLBACK;", operation: "roll back rejecting lyric match")
                throw error
            }
        }
    }

    @discardableResult
    func restoreRejected(_ trackId: String, fingerprint: String) -> LyricsResult? {
        try? restoreRejectedReportingErrors(trackId, fingerprint: fingerprint)
    }

    /// Alias for callers that phrase the operation as un-rejecting.
    @discardableResult
    func unreject(_ trackId: String, fingerprint: String) -> LyricsResult? {
        restoreRejected(trackId, fingerprint: fingerprint)
    }

    @discardableResult
    func restoreRejectedReportingErrors(_ trackId: String,
                                        fingerprint: String,
                                        fallbackQuery: TrackQuery? = nil,
                                        provider: LyricsProviderKind? = nil) throws -> LyricsResult? {
        try queue.sync {
            try execute("BEGIN IMMEDIATE;", operation: "begin restore")
            do {
                let candidate = try rejectedCandidate(trackId, fingerprint: fingerprint)
                if let candidate {
                    try appendRestoredCandidate(candidate, trackId: trackId,
                                                fallbackQuery: fallbackQuery,
                                                provider: provider)
                }
                let statement = try prepare(
                    "DELETE FROM rejected WHERE track_id=? AND fingerprint=?;",
                    operation: "restore lyric match")
                defer { sqlite3_finalize(statement) }
                try bind(trackId, to: statement, at: 1, operation: "restore lyric match")
                try bind(fingerprint, to: statement, at: 2, operation: "restore lyric match")
                try stepDone(statement, operation: "restore lyric match")
                try updateUsableLyricsFlag(trackId)
                try execute("COMMIT;", operation: "commit restore")
                return candidate
            } catch {
                try? execute("ROLLBACK;", operation: "roll back restore")
                throw error
            }
        }
    }

    func restoreAllRejected(for trackId: String? = nil) {
        try? restoreAllRejectedReportingErrors(for: trackId)
    }

    func restoreAllRejectedReportingErrors(for trackId: String? = nil) throws {
        try queue.sync {
            try execute("BEGIN IMMEDIATE;", operation: "begin restoring matches")
            do {
                let matches = try rejectedMatchesUnlocked(for: trackId)
                for match in matches {
                    if let candidate = match.candidate {
                        try appendRestoredCandidate(candidate, trackId: match.trackId)
                    }
                    try deleteRejectedUnlocked(trackId: match.trackId,
                                               fingerprint: match.fingerprint)
                    try updateUsableLyricsFlag(match.trackId)
                }
                try execute("COMMIT;", operation: "commit restoring matches")
            } catch {
                try? execute("ROLLBACK;", operation: "roll back restoring matches")
                throw error
            }
        }
    }

    /// Clears cached lyrics, offsets, and rejected-match history. Spotify tokens
    /// and app preferences live elsewhere and are intentionally untouched.
    func clearAll() {
        try? clearAllReportingErrors()
    }

    func clearAllReportingErrors() throws {
        try queue.sync {
            // Overwrite deleted payloads before returning pages to SQLite's
            // freelist, then compact the database after the transaction.
            try execute("PRAGMA secure_delete=ON;", operation: "enable secure deletion")
            try execute("BEGIN IMMEDIATE;", operation: "begin clearing library")
            do {
                try execute("DELETE FROM rejected;", operation: "clear rejected matches")
                try execute("DELETE FROM lookup_attempts;", operation: "clear lookup attempts")
                try execute("DELETE FROM library_scan_state;",
                            operation: "clear library scan cursors")
                try execute("DELETE FROM lyrics;", operation: "clear cached lyrics")
                try execute("COMMIT;", operation: "commit clearing library")
            } catch {
                try? execute("ROLLBACK;", operation: "roll back clearing library")
                throw error
            }
            // These run only after a successful commit. If compaction fails the
            // rows are still gone, but callers are correctly told that physical
            // cleanup was incomplete; no impossible rollback is attempted.
            do {
                try checkpointAndVerify()
                try execute("VACUUM;", operation: "remove deleted library pages")
            } catch {
                let detail = error.localizedDescription
                let wrapped = LyricsStoreError.cleanupIncomplete(detail)
                latestError = wrapped
                throw wrapped
            }
        }
    }

    // MARK: Private database helpers (must run on `queue`)

    private struct Row {
        var candidates: [LyricsResult]
        var selected: Int
        var offsetMs: Int
        var lookupKind: String?
        var updatedAt: TimeInterval
    }

    private func rawRow(_ trackId: String) throws -> Row? {
        let statement = try prepare(
            "SELECT candidates,selected,offset_ms,lookup_kind,updated_at FROM lyrics WHERE track_id=?;",
            operation: "read cached lyrics")
        defer { sqlite3_finalize(statement) }
        try bind(trackId, to: statement, at: 1, operation: "read cached lyrics")
        let code = sqlite3_step(statement)
        if code == SQLITE_DONE { return nil }
        guard code == SQLITE_ROW, let json = columnText(statement, 0) else {
            throw sqliteError("read cached lyrics", code)
        }
        guard let data = json.data(using: .utf8) else {
            throw LyricsStoreError.decoding("Cached text is not UTF-8.")
        }
        let candidates: [LyricsResult]
        do { candidates = try decoder.decode([LyricsResult].self, from: data) }
        catch { throw LyricsStoreError.decoding(error.localizedDescription) }
        return Row(candidates: candidates,
                   selected: Int(sqlite3_column_int(statement, 1)),
                   offsetMs: Int(sqlite3_column_int(statement, 2)),
                   lookupKind: columnText(statement, 3),
                   updatedAt: sqlite3_column_double(statement, 4))
    }

    private func candidates(in row: Row,
                            compatibleWith provider: LyricsProviderKind?) -> [LyricsResult] {
        guard let provider else { return row.candidates }
        switch provider {
        case .auto:
            // Auto always prefers LRCLIB, so a NetEase-only cache produced by
            // an explicit NetEase lookup must not bypass that primary check.
            if row.lookupKind == LyricsProviderKind.netease.rawValue { return [] }
            if row.lookupKind == nil {
                return row.candidates.filter {
                    $0.source.caseInsensitiveCompare("LRCLIB") == .orderedSame
                }
            }
            return row.candidates
        case .lrclib:
            return row.candidates.filter { $0.source.caseInsensitiveCompare("LRCLIB") == .orderedSame }
        case .netease:
            return row.candidates.filter { $0.source.caseInsensitiveCompare("NetEase") == .orderedSame }
        }
    }

    private func usableCandidates(in row: Row, provider: LyricsProviderKind?,
                                  rejected: Set<String>) -> [LyricsResult] {
        candidates(in: row, compatibleWith: provider)
            .filter { !$0.isRejected(by: rejected) }
    }

    private func rejectedSet(_ trackId: String) throws -> Set<String> {
        let statement = try prepare("SELECT fingerprint FROM rejected WHERE track_id=?;",
                                    operation: "read rejected matches")
        defer { sqlite3_finalize(statement) }
        try bind(trackId, to: statement, at: 1, operation: "read rejected matches")
        var output = Set<String>()
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw sqliteError("read rejected matches", code) }
            if let text = columnText(statement, 0) { output.insert(text) }
        }
        return output
    }

    private func rejectedMatchesUnlocked(for trackId: String?) throws -> [RejectedMatch] {
        let sql: String
        if trackId == nil {
            sql = "SELECT track_id,fingerprint,label,source,candidate_json,rejected_at FROM rejected ORDER BY rejected_at DESC;"
        } else {
            sql = "SELECT track_id,fingerprint,label,source,candidate_json,rejected_at FROM rejected WHERE track_id=? ORDER BY rejected_at DESC;"
        }
        let statement = try prepare(sql, operation: "list rejected matches")
        defer { sqlite3_finalize(statement) }
        if let trackId {
            try bind(trackId, to: statement, at: 1, operation: "list rejected matches")
        }
        var output: [RejectedMatch] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw sqliteError("list rejected matches", code) }
            let id = columnText(statement, 0) ?? ""
            let fingerprint = columnText(statement, 1) ?? ""
            let json = columnText(statement, 4)
            let candidate = json.flatMap { text -> LyricsResult? in
                guard let data = text.data(using: .utf8) else { return nil }
                return try? decoder.decode(LyricsResult.self, from: data)
            }
            let stamp = sqlite3_column_type(statement, 5) == SQLITE_NULL
                ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 5))
            output.append(RejectedMatch(
                trackId: id, fingerprint: fingerprint,
                label: columnText(statement, 2), source: columnText(statement, 3),
                rejectedAt: stamp, candidate: candidate))
        }
        return output
    }

    private func rejectedCandidate(_ trackId: String,
                                   fingerprint: String) throws -> LyricsResult? {
        let statement = try prepare(
            "SELECT candidate_json FROM rejected WHERE track_id=? AND fingerprint=?;",
            operation: "read rejected lyric match")
        defer { sqlite3_finalize(statement) }
        try bind(trackId, to: statement, at: 1, operation: "read rejected lyric match")
        try bind(fingerprint, to: statement, at: 2, operation: "read rejected lyric match")
        let code = sqlite3_step(statement)
        if code == SQLITE_DONE { return nil }
        guard code == SQLITE_ROW else { throw sqliteError("read rejected lyric match", code) }
        guard let json = columnText(statement, 0), let data = json.data(using: .utf8) else {
            return nil
        }
        do { return try decoder.decode(LyricsResult.self, from: data) }
        catch { throw LyricsStoreError.decoding(error.localizedDescription) }
    }

    private func deleteRejectedUnlocked(trackId: String, fingerprint: String) throws {
        let statement = try prepare(
            "DELETE FROM rejected WHERE track_id=? AND fingerprint=?;",
            operation: "restore rejected matches")
        defer { sqlite3_finalize(statement) }
        try bind(trackId, to: statement, at: 1,
                 operation: "restore rejected matches")
        try bind(fingerprint, to: statement, at: 2,
                 operation: "restore rejected matches")
        try stepDone(statement, operation: "restore rejected matches")
    }

    private func appendRestoredCandidate(_ candidate: LyricsResult,
                                         trackId: String,
                                         fallbackQuery: TrackQuery? = nil,
                                         provider: LyricsProviderKind? = nil) throws {
        guard var row = try rawRow(trackId) else {
            guard let query = fallbackQuery else { return }
            let json = try encode([candidate])
            let statement = try prepare(
                """
                INSERT INTO lyrics(track_id,title,artist,album,duration,candidates,selected,lookup_kind,has_usable_lyrics,updated_at)
                VALUES(?,?,?,?,?,?,0,?,0,?);
                """,
                operation: "restore lyric content")
            defer { sqlite3_finalize(statement) }
            try bind(trackId, to: statement, at: 1, operation: "restore lyric content")
            try bind(query.title, to: statement, at: 2, operation: "restore lyric content")
            try bind(query.artist, to: statement, at: 3, operation: "restore lyric content")
            try bind(query.album, to: statement, at: 4, operation: "restore lyric content")
            try bind(Int32(clamping: query.durationSec), to: statement, at: 5,
                     operation: "restore lyric content")
            try bind(json, to: statement, at: 6, operation: "restore lyric content")
            try bindOptional(provider?.rawValue, to: statement, at: 7,
                             operation: "restore lyric content")
            try bind(Date().timeIntervalSince1970, to: statement, at: 8,
                     operation: "restore lyric content")
            try stepDone(statement, operation: "restore lyric content")
            return
        }
        guard !row.candidates.contains(where: { $0.fingerprint == candidate.fingerprint }) else {
            return
        }
        row.candidates.append(candidate)
        let json = try encode(row.candidates)
        let statement = try prepare("UPDATE lyrics SET candidates=? WHERE track_id=?;",
                                    operation: "restore lyric content")
        defer { sqlite3_finalize(statement) }
        try bind(json, to: statement, at: 1, operation: "restore lyric content")
        try bind(trackId, to: statement, at: 2, operation: "restore lyric content")
        try stepDone(statement, operation: "restore lyric content")
    }

    @discardableResult
    private func ensureColumn(table: String, column: String,
                              definition: String) throws -> Bool {
        let statement = try prepare("PRAGMA table_info(\(table));",
                                    operation: "inspect \(table) schema")
        defer { sqlite3_finalize(statement) }
        var found = false
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw sqliteError("inspect \(table) schema", code) }
            if columnText(statement, 1) == column { found = true }
        }
        if !found {
            try execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition);",
                        operation: "migrate \(table).\(column)")
            return true
        }
        return false
    }

    /// Runs only when upgrading a database created before the lightweight
    /// count column existed. Normal Settings refreshes then remain a single
    /// SQL COUNT rather than decoding every lyric payload on the main thread.
    private func rebuildUsableLyricsFlags() throws {
        let statement = try prepare(
            "SELECT track_id,candidates FROM lyrics WHERE has_usable_lyrics < 0;",
                                    operation: "migrate cached lyric counts")
        var flags: [(String, Bool)] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else {
                sqlite3_finalize(statement)
                throw sqliteError("migrate cached lyric counts", code)
            }
            guard let id = columnText(statement, 0),
                  let json = columnText(statement, 1),
                  let data = json.data(using: .utf8) else { continue }
            do {
                let candidates = try decoder.decode([LyricsResult].self, from: data)
                let rejected = try rejectedSet(id)
                flags.append((id, candidates.contains { !$0.isRejected(by: rejected) }))
            } catch {
                sqlite3_finalize(statement)
                throw LyricsStoreError.decoding(error.localizedDescription)
            }
        }
        sqlite3_finalize(statement)
        for (id, hasUsable) in flags {
            try writeUsableLyricsFlag(hasUsable, trackId: id)
        }
    }

    private func updateUsableLyricsFlag(_ trackId: String) throws {
        guard let row = try rawRow(trackId) else { return }
        let rejected = try rejectedSet(trackId)
        let hasUsable = row.candidates.contains { !$0.isRejected(by: rejected) }
        try writeUsableLyricsFlag(hasUsable, trackId: trackId)
    }

    private func writeUsableLyricsFlag(_ hasUsable: Bool, trackId: String) throws {
        let statement = try prepare(
            "UPDATE lyrics SET has_usable_lyrics=? WHERE track_id=?;",
            operation: "update cached lyric count")
        defer { sqlite3_finalize(statement) }
        try bind(Int32(hasUsable ? 1 : 0), to: statement, at: 1,
                 operation: "update cached lyric count")
        try bind(trackId, to: statement, at: 2,
                 operation: "update cached lyric count")
        try stepDone(statement, operation: "update cached lyric count")
    }

    private func checkpointAndVerify() throws {
        let statement = try prepare("PRAGMA wal_checkpoint(TRUNCATE);",
                                    operation: "compact library")
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_ROW else { throw sqliteError("compact library", code) }
        let busy = sqlite3_column_int(statement, 0)
        let logFrames = sqlite3_column_int(statement, 1)
        let checkpointedFrames = sqlite3_column_int(statement, 2)
        guard busy == 0 else {
            throw LyricsStoreError.sqlite(
                operation: "compact library", code: SQLITE_BUSY,
                message: "WAL checkpoint remained busy (\(checkpointedFrames)/\(logFrames) frames).")
        }
        let completion = sqlite3_step(statement)
        guard completion == SQLITE_DONE else {
            throw sqliteError("finish compacting library", completion)
        }
    }

    private func writeLibraryScanCursor(_ cursor: Int,
                                        for sourceKey: String) throws {
        let statement = try prepare("""
            INSERT INTO library_scan_state(source_key,cursor) VALUES(?,?)
            ON CONFLICT(source_key) DO UPDATE SET cursor=excluded.cursor;
            """, operation: "save library scan cursor")
        defer { sqlite3_finalize(statement) }
        try bind(sourceKey, to: statement, at: 1,
                 operation: "save library scan cursor")
        let code = sqlite3_bind_int64(statement, 2, sqlite3_int64(max(0, cursor)))
        guard code == SQLITE_OK else { throw sqliteError("save library scan cursor", code) }
        try stepDone(statement, operation: "save library scan cursor")
    }

    private func execute(_ sql: String, operation: String) throws {
        guard let db else { throw LyricsStoreError.unavailable("Database is not open.") }
        var errorPointer: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(db, sql, nil, nil, &errorPointer)
        if code != SQLITE_OK {
            let message = errorPointer.map { String(cString: $0) } ?? sqliteMessage()
            sqlite3_free(errorPointer)
            let error = LyricsStoreError.sqlite(operation: operation, code: code, message: message)
            latestError = error
            throw error
        }
    }

    private func prepare(_ sql: String, operation: String) throws -> OpaquePointer {
        guard let db else { throw LyricsStoreError.unavailable("Database is not open.") }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw sqliteError(operation, code) }
        return statement
    }

    private func stepDone(_ statement: OpaquePointer, operation: String) throws {
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE else { throw sqliteError(operation, code) }
    }

    private func bind(_ value: String, to statement: OpaquePointer, at index: Int32,
                      operation: String) throws {
        let code = sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        guard code == SQLITE_OK else { throw sqliteError(operation, code) }
    }

    private func bindOptional(_ value: String?, to statement: OpaquePointer, at index: Int32,
                              operation: String) throws {
        if let value { try bind(value, to: statement, at: index, operation: operation) }
        else {
            let code = sqlite3_bind_null(statement, index)
            guard code == SQLITE_OK else { throw sqliteError(operation, code) }
        }
    }

    private func bind(_ value: Int32, to statement: OpaquePointer, at index: Int32,
                      operation: String) throws {
        let code = sqlite3_bind_int(statement, index, value)
        guard code == SQLITE_OK else { throw sqliteError(operation, code) }
    }

    private func bind(_ value: Double, to statement: OpaquePointer, at index: Int32,
                      operation: String) throws {
        let code = sqlite3_bind_double(statement, index, value)
        guard code == SQLITE_OK else { throw sqliteError(operation, code) }
    }

    private func encode<T: Encodable>(_ value: T) throws -> String {
        do {
            let data = try encoder.encode(value)
            guard let string = String(data: data, encoding: .utf8) else {
                throw LyricsStoreError.encoding("Encoded data is not UTF-8.")
            }
            return string
        } catch let error as LyricsStoreError {
            throw error
        } catch {
            throw LyricsStoreError.encoding(error.localizedDescription)
        }
    }

    private func columnText(_ statement: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    private func sqliteError(_ operation: String, _ code: Int32) -> LyricsStoreError {
        let error = LyricsStoreError.sqlite(operation: operation, code: code,
                                            message: sqliteMessage())
        latestError = error
        return error
    }

    private func sqliteMessage() -> String {
        guard let db, let pointer = sqlite3_errmsg(db) else { return "Unknown database error" }
        return String(cString: pointer)
    }
}
