import Foundation

enum LibraryPhase: Equatable {
    case preflight
    case gathering
    case ready
    case fetching
    case paused
    case cancelling
    case cancelled
    case complete
}

struct LibraryProgress {
    var done: Int
    var total: Int
    var phase: String
    var stage: LibraryPhase = .gathering
    var discovered: Int = 0
    var added: Int = 0
    var failed: Int = 0
    var deferred: Int = 0
    var canCancel: Bool = true
    var canPause: Bool = true
}

/// Builds the offline lyrics library from Spotify's available library proxies.
/// Spotify does not expose full yearly history, so top/recent/saved content is
/// gathered within a bounded per-run request budget.
final class LibraryBuilder {
    static let shared = LibraryBuilder()

    struct Limits {
        var discoveredTracks = 5_000
        var lyricLookupsPerRun = 300
        var playlistsPerRun = 50
        var playlistRawItemsPerRun = 1_500
        var playlistRawItemsPerPlaylist = 200
        var likedTracks = 5_000
        var likedTracksPerRun = 2_000
        var savedAlbumRawTracksPerRun = 1_000
        var savedAlbumItemsPerRun = 50
        var concurrentLyricLookups = 3
    }

    struct Result {
        var added: Int
        var scanned: Int
        var totalTracks: Int
        var sources: String
        var note: String?
        var failed: Int = 0
        var deferred: Int = 0
        var cancelled: Bool = false
        var sourceErrors: [String] = []

        var unsuccessful: Bool {
            cancelled
                || (scanned == 0 && !sourceErrors.isEmpty)
                || (scanned > 0 && failed == scanned)
        }
    }

    private struct Control {
        var running = false
        var cancelRequested = false
        var paused = false
    }

    private let limits: Limits
    private let controlLock = NSLock()
    private var control = Control()

    init(limits: Limits = Limits()) { self.limits = limits }

    var isRunning: Bool { withControl { $0.running } }
    var isPaused: Bool { withControl { $0.paused } }

    /// Cooperative cancellation. In-flight requests finish or observe Task
    /// cancellation; no additional discovery pages/batches are started.
    func cancel() {
        mutateControl { state in
            guard state.running else { return }
            state.cancelRequested = true
            state.paused = false
        }
    }

    func pause() {
        mutateControl { state in
            if state.running { state.paused = true }
        }
    }

    func resume() {
        mutateControl { $0.paused = false }
    }

    func run(client: SpotifyClient, store: LyricsStore, kind: LyricsProviderKind,
             progress: @escaping (LibraryProgress) -> Void) async -> Result {
        // Nobody waits for a single request here, so sit out short rate limits.
        await SpotifyRateGate.$patience.withValue(60) {
            await runPatiently(client: client, store: store, kind: kind, progress: progress)
        }
    }

    private func runPatiently(client: SpotifyClient, store: LyricsStore, kind: LyricsProviderKind,
                              progress: @escaping (LibraryProgress) -> Void) async -> Result {
        guard beginRun() else {
            return Result(added: 0, scanned: 0, totalTracks: store.trackCount(),
                          sources: "", note: "A library update is already running.",
                          failed: 1,
                          sourceErrors: ["A library update is already running."])
        }
        defer { finishRun() }

        var tracks: [String: TrackQuery] = [:]
        var orderedIds: [String] = []
        var sourceCounts: [(String, Int)] = []
        var errors: [String] = []
        var notes: [String] = []

        func emit(_ stage: LibraryPhase, _ text: String, done: Int = 0,
                  total: Int = 0, added: Int = 0, failed: Int = 0,
                  deferred: Int = 0) {
            progress(LibraryProgress(done: done, total: total, phase: text,
                                     stage: stage, discovered: tracks.count,
                                     added: added, failed: failed, deferred: deferred,
                                     canCancel: stage != .complete,
                                     canPause: stage == .fetching || stage == .paused))
        }

        func add(_ label: String, _ list: [SpotifyClient.QueuedTrack]) {
            for track in list where tracks.count < limits.discoveredTracks {
                if tracks[track.id] == nil { orderedIds.append(track.id) }
                tracks[track.id] = track.query
            }
            sourceCounts.append((label, list.count))
        }

        func record(_ label: String, _ error: Error) {
            errors.append("\(label): \(humanError(error))")
        }

        emit(.preflight, "Checking local library…")
        do {
            _ = try store.cacheStateReportingErrors(for: "__lyrbar_preflight__")
            _ = try store.rejectedReportingErrors("__lyrbar_preflight__")
            _ = try store.orderedLookupTrackIDsReportingErrors([])
            _ = try store.libraryScanCursorReportingErrors(for: "__lyrbar_preflight__")
        } catch {
            let message = humanError(error)
            return Result(added: 0, scanned: 0, totalTracks: store.trackCount(),
                          sources: "", note: message, failed: 1,
                          sourceErrors: [message])
        }

        emit(.preflight, "Checking Spotify access…")
        var currentUserId: String?
        do { currentUserId = try await client.currentUserId() }
        catch { record("Spotify profile", error) }
        if await stopOrWaitIfNeeded(progress: progress, discovered: tracks.count) {
            return cancelledResult(store: store, sources: "", errors: errors)
        }

        for range in ["long_term", "medium_term", "short_term"] {
            emit(.gathering, "Gathering top tracks…")
            do { add("top", try await client.topTracks(timeRange: range)) }
            catch { record("Top tracks", error) }
            if await stopOrWaitIfNeeded(progress: progress, discovered: tracks.count) {
                return cancelledResult(store: store, sources: sourceSummary(sourceCounts),
                                       errors: errors)
            }
        }

        emit(.gathering, "Gathering recent tracks…")
        do { add("recent", try await client.recentlyPlayed()) }
        catch { record("Recently played", error) }
        if await stopOrWaitIfNeeded(progress: progress, discovered: tracks.count) {
            return cancelledResult(store: store, sources: sourceSummary(sourceCounts),
                                   errors: errors)
        }

        emit(.gathering, "Gathering Liked Songs…")
        if let currentUserId {
            let likedCursorKey = "liked:\(currentUserId)"
            var likedOffset: Int
            do {
                likedOffset = try store.libraryScanCursorReportingErrors(for: likedCursorKey)
                if likedOffset >= limits.likedTracks { likedOffset = 0 }
            } catch {
                let message = humanError(error)
                errors.append("Local library: \(message)")
                return Result(added: 0, scanned: 0, totalTracks: store.trackCount(),
                              sources: sourceSummary(sourceCounts), note: message,
                              failed: 1, sourceErrors: errors)
            }
            var likedRawItems = 0
            var likedHasMore = false
            while likedOffset < limits.likedTracks,
                  likedRawItems < limits.likedTracksPerRun,
                  tracks.count < limits.discoveredTracks {
                do {
                    let pageSize = min(50, limits.likedTracks - likedOffset,
                                       limits.likedTracksPerRun - likedRawItems)
                    let page = try await client.savedTracksPage(limit: pageSize,
                                                                offset: likedOffset)
                    if page.rawItemCount == 0 {
                        try store.setLibraryScanCursorReportingErrors(0, for: likedCursorKey)
                        break
                    }
                    add("liked", page.tracks)
                    likedOffset += page.rawItemCount
                    likedRawItems += page.rawItemCount
                    let reachedEnd = page.rawItemCount < pageSize
                        || likedOffset >= limits.likedTracks
                    likedHasMore = !reachedEnd
                    try store.setLibraryScanCursorReportingErrors(
                        reachedEnd ? 0 : likedOffset, for: likedCursorKey)
                    if reachedEnd { break }
                } catch {
                    record("Liked Songs", error)
                    break
                }
                emit(.gathering, "Gathering Liked Songs…")
                if await stopOrWaitIfNeeded(progress: progress, discovered: tracks.count) {
                    return cancelledResult(store: store, sources: sourceSummary(sourceCounts),
                                           errors: errors)
                }
            }
            if likedHasMore && likedRawItems >= limits.likedTracksPerRun {
                notes.append("Liked Songs: the next library update continues from item \(likedOffset + 1).")
            }
        } else {
            errors.append("Liked Songs: skipped because the current Spotify user could not be verified.")
        }

        emit(.gathering, "Scanning owned playlists…")
        if let currentUserId {
            do {
                let pageCursorKey = "playlist-library:\(currentUserId)"
                let pageIndexKey = "playlist-page-index:\(currentUserId)"
                let pageOffset = try store.libraryScanCursorReportingErrors(
                    for: pageCursorKey)
                let pageSize = min(50, max(1, limits.playlistsPerRun))
                let page = try await client.playlistsPage(
                    limit: pageSize, offset: pageOffset)
                let owned = page.playlists.filter { $0.ownerId == currentUserId }
                let ownedStart = min(
                    try store.libraryScanCursorReportingErrors(for: pageIndexKey),
                    owned.count)
                var playlistRawRemaining = limits.playlistRawItemsPerRun
                var processed = 0
                var longPlaylistHasMore = false
                for playlist in owned.dropFirst(ownedStart)
                    where tracks.count < limits.discoveredTracks
                        && playlistRawRemaining > 0 {
                    if await stopOrWaitIfNeeded(progress: progress,
                                                discovered: tracks.count) { break }
                    if cancellationRequested { break }
                    do {
                        let cursorKey = "playlist:\(playlist.id)"
                        let trackOffset = try store.libraryScanCursorReportingErrors(
                            for: cursorKey)
                        let scan = try await client.playlistTracksScan(
                            playlist.id, startOffset: trackOffset,
                            rawItemLimit: min(limits.playlistRawItemsPerPlaylist,
                                              playlistRawRemaining),
                            shouldContinue: { !self.cancellationRequested }
                        )
                        if cancellationRequested {
                            if scan.rawItemCount > 0 {
                                try store.setLibraryScanCursorReportingErrors(
                                    scan.reachedEnd ? 0 : scan.nextOffset,
                                    for: cursorKey)
                                add("playlists", scan.tracks)
                            }
                            break
                        }
                        playlistRawRemaining -= scan.rawItemCount
                        if !scan.reachedEnd { longPlaylistHasMore = true }
                        try store.setLibraryScanCursorReportingErrors(
                            scan.reachedEnd ? 0 : scan.nextOffset, for: cursorKey)
                        add("playlists", scan.tracks)
                    } catch {
                        if error is CancellationError || cancellationRequested { break }
                        record("Playlist \(playlist.name)", error)
                    }
                    processed += 1
                    try store.setLibraryScanCursorReportingErrors(
                        ownedStart + processed, for: pageIndexKey)
                    emit(.gathering, "Scanning owned playlists…")
                }
                if !cancellationRequested {
                    let nextOwnedIndex = ownedStart + processed
                    if nextOwnedIndex >= owned.count {
                        let reachedEnd = page.rawItemCount < pageSize
                        try store.setLibraryScanCursorsReportingErrors([
                            pageCursorKey: reachedEnd ? 0 : pageOffset + page.rawItemCount,
                            pageIndexKey: 0,
                        ])
                    }
                }
                if ownedStart + processed < owned.count {
                    notes.append("Playlists: the next update continues with more owned playlists in this page.")
                } else if page.rawItemCount == pageSize {
                    notes.append("Playlists: the next update continues with the next playlist-library page.")
                }
                if longPlaylistHasMore {
                    notes.append("Playlists: the next update continues through long playlists.")
                }
            } catch {
                record("Playlists", error)
            }
        } else {
            // Never treat every followed playlist as owned when /me failed.
            errors.append("Playlists: skipped because the current Spotify user could not be verified.")
        }

        if cancellationRequested {
            return cancelledResult(store: store, sources: sourceSummary(sourceCounts),
                                   errors: errors)
        }

        emit(.gathering, "Scanning saved albums…")
        if tracks.count < limits.discoveredTracks, let currentUserId {
            do {
                let albumCursorKey = "saved-albums:\(currentUserId)"
                let albumTrackCursorKey = "saved-album-track:\(currentUserId)"
                let albumOffset = try store.libraryScanCursorReportingErrors(
                    for: albumCursorKey)
                let albumTrackOffset = try store.libraryScanCursorReportingErrors(
                    for: albumTrackCursorKey)
                let scan = try await client.savedAlbumsTracksScan(
                    startAlbumOffset: albumOffset,
                    startTrackOffset: albumTrackOffset,
                    rawTrackLimit: min(limits.savedAlbumRawTracksPerRun,
                                       limits.discoveredTracks - tracks.count),
                    albumItemLimit: limits.savedAlbumItemsPerRun,
                    shouldContinue: { !self.cancellationRequested }
                )
                try store.setLibraryScanCursorsReportingErrors([
                    albumCursorKey: scan.reachedEnd ? 0 : scan.nextAlbumOffset,
                    albumTrackCursorKey: scan.reachedEnd ? 0 : scan.nextTrackOffset,
                ])
                add("albums", scan.tracks)
                if !scan.reachedEnd {
                    notes.append("Saved albums: the next library update continues with later albums.")
                }
            } catch { record("Saved albums", error) }
        } else if tracks.count < limits.discoveredTracks {
            errors.append("Saved albums: skipped because the current Spotify user could not be verified.")
        }
        if cancellationRequested {
            return cancelledResult(store: store, sources: sourceSummary(sourceCounts),
                                   errors: errors)
        }

        let sources = sourceSummary(sourceCounts)
        guard !tracks.isEmpty else {
            let messages = errors + notes
            let note = messages.isEmpty
                ? "No tracks found. Reconnect Spotify if library permissions changed."
                : messages.joined(separator: "\n")
            return Result(added: 0, scanned: 0, totalTracks: store.trackCount(),
                          sources: sources, note: note, sourceErrors: errors)
        }

        var pendingIds: [String] = []
        do {
            for id in orderedIds where try store.shouldFetchLyricsReportingErrors(
                id, provider: kind
            ) {
                pendingIds.append(id)
            }
            pendingIds = try store.orderedLookupTrackIDsReportingErrors(pendingIds)
        } catch {
            let message = humanError(error)
            errors.append("Local library: \(message)")
            return Result(added: 0, scanned: 0, totalTracks: store.trackCount(),
                          sources: sources, note: errors.joined(separator: "\n"),
                          failed: 1, sourceErrors: errors)
        }
        let selectedIds = Array(pendingIds.prefix(limits.lyricLookupsPerRun))
        let deferred = max(0, pendingIds.count - selectedIds.count)
        let items = selectedIds.compactMap { id in tracks[id].map { (id, $0) } }
        emit(.ready,
             items.isEmpty ? "Library is up to date." : "Ready to fetch lyrics.",
             total: items.count, deferred: deferred)

        if items.isEmpty {
            let messages = errors + notes
            return Result(added: 0, scanned: 0, totalTracks: store.trackCount(),
                          sources: sources,
                          note: messages.isEmpty ? nil : messages.joined(separator: "\n"),
                          deferred: deferred, sourceErrors: errors)
        }

        enum LookupOutcome {
            case added
            case noLyrics
            case failed(String)
            case cancelled
        }

        var done = 0
        var added = 0
        var failed = 0
        var lookupErrors: [String] = []
        var start = 0
        let batchSize = max(1, limits.concurrentLyricLookups)
        emit(.fetching, "Fetching lyrics…", total: items.count, deferred: deferred)

        while start < items.count {
            if await stopOrWaitIfNeeded(progress: progress, discovered: tracks.count,
                                        done: done, total: items.count, added: added,
                                        failed: failed, deferred: deferred) { break }
            let batch = Array(items[start..<min(start + batchSize, items.count)])
            await withTaskGroup(of: LookupOutcome.self) { group in
                for (id, query) in batch {
                    group.addTask { [weak self] in
                        guard let self, !self.cancellationRequested,
                              !Task.isCancelled else { return .cancelled }
                        do {
                            // Recording before disclosure both verifies storage
                            // health and rotates persistent failures behind tracks
                            // that have never received their first attempt.
                            try store.recordLookupAttemptReportingErrors(id)
                            let rejected = try store.rejectedReportingErrors(id)
                            let results = try await LyricsService.resolveReportingErrors(
                                query, kind: kind,
                                excludingFingerprints: rejected)
                            guard !self.cancellationRequested, !Task.isCancelled else {
                                return .cancelled
                            }
                            if results.isEmpty {
                                try store.upsertReportingErrors(trackId: id, query: query,
                                                                candidates: [], selected: 0,
                                                                provider: kind)
                                return .noLyrics
                            }
                            try store.upsertReportingErrors(trackId: id, query: query,
                                                            candidates: results, selected: 0,
                                                            provider: kind)
                            return .added
                        } catch is CancellationError {
                            return .cancelled
                        } catch {
                            return .failed(error.localizedDescription)
                        }
                    }
                }
                for await outcome in group {
                    switch outcome {
                    case .added: done += 1; added += 1
                    case .noLyrics: done += 1
                    case .failed(let message):
                        done += 1; failed += 1
                        if lookupErrors.count < 5 { lookupErrors.append(message) }
                    case .cancelled: break
                    }
                    emit(.fetching, "Fetching lyrics…", done: done,
                         total: items.count, added: added, failed: failed,
                         deferred: deferred)
                }
            }
            start += batchSize
            if start < items.count, !cancellationRequested {
                // A small gap between batches keeps provider traffic polite.
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }

        let wasCancelled = cancellationRequested || Task.isCancelled
        if failed > 0 {
            errors.append("Lyrics: \(failed) lookup\(failed == 1 ? "" : "s") failed."
                          + (lookupErrors.isEmpty ? "" : " \(lookupErrors.joined(separator: " · "))"))
        }
        if deferred > 0 {
            notes.append("\(deferred) uncached track\(deferred == 1 ? " was" : "s were") deferred to a later run to protect provider limits.")
        }
        let messages = errors + notes
        let note = messages.isEmpty ? nil : messages.joined(separator: "\n")
        emit(wasCancelled ? .cancelled : .complete,
             wasCancelled ? "Library update cancelled." : "Library update complete.",
             done: done, total: items.count, added: added, failed: failed,
             deferred: deferred)
        return Result(added: added, scanned: done, totalTracks: store.trackCount(),
                      sources: sources, note: note, failed: failed,
                      deferred: deferred, cancelled: wasCancelled,
                      sourceErrors: errors)
    }

    private var cancellationRequested: Bool {
        withControl { $0.cancelRequested }
    }

    private func stopOrWaitIfNeeded(progress: @escaping (LibraryProgress) -> Void,
                                    discovered: Int, done: Int = 0, total: Int = 0,
                                    added: Int = 0, failed: Int = 0,
                                    deferred: Int = 0) async -> Bool {
        while true {
            if Task.isCancelled || cancellationRequested { return true }
            if !isPaused { return false }
            progress(LibraryProgress(done: done, total: total,
                                     phase: "Library update paused.", stage: .paused,
                                     discovered: discovered, added: added,
                                     failed: failed, deferred: deferred,
                                     canCancel: true, canPause: true))
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private func cancelledResult(store: LyricsStore, sources: String,
                                 errors: [String]) -> Result {
        Result(added: 0, scanned: 0, totalTracks: store.trackCount(),
               sources: sources,
               note: errors.isEmpty ? "Library update cancelled." : errors.joined(separator: "\n"),
               cancelled: true, sourceErrors: errors)
    }

    private func sourceSummary(_ counts: [(String, Int)]) -> String {
        let merged = Dictionary(counts, uniquingKeysWith: +)
        let order = ["top", "liked", "recent", "playlists", "albums"]
        return order.compactMap { key in merged[key].map { "\(key) \($0)" } }
            .joined(separator: " · ")
    }

    private func humanError(_ error: Error) -> String {
        if case SpotifyError.forbidden(let message) = error {
            return message.isEmpty
                ? "Access denied; reconnect Spotify to grant library permissions."
                : message
        }
        if case SpotifyError.http(403, _) = error {
            return "Access denied; reconnect Spotify to grant library permissions."
        }
        return error.localizedDescription
    }

    private func beginRun() -> Bool {
        controlLock.lock()
        defer { controlLock.unlock() }
        guard !control.running else { return false }
        control = Control(running: true, cancelRequested: false, paused: false)
        return true
    }

    private func finishRun() {
        mutateControl { $0 = Control() }
    }

    private func withControl<T>(_ body: (Control) -> T) -> T {
        controlLock.lock()
        defer { controlLock.unlock() }
        return body(control)
    }

    private func mutateControl(_ body: (inout Control) -> Void) {
        controlLock.lock()
        body(&control)
        controlLock.unlock()
    }
}
