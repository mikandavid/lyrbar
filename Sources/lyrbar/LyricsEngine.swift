import Foundation

@MainActor
protocol LyricsEngineDelegate: AnyObject {
    func engineDidUpdateStatusText(_ text: String)
    func engineDidLoadLyrics()                 // candidate set changed → rebuild popover
    func engineDidChangeCurrentLine(_ index: Int?)
    func engineDidUpdateUpNext(_ upNext: UpNext?)   // queue preview changed
    func engineDidUpdateState(_ state: LyricsEngineState)
    /// Play state, position, device, shuffle, repeat or liked state changed.
    func engineDidUpdatePlayback()
}

extension LyricsEngineDelegate {
    func engineDidUpdateState(_ state: LyricsEngineState) {}
    func engineDidUpdatePlayback() {}
}

/// Changes the user just made that Spotify may not report back yet. A poll that
/// lands within the grace period keeps these values instead of flicking the
/// controls back to the old state for a moment.
struct PendingPlayback: Equatable {
    static let gracePeriod: TimeInterval = 3

    var trackId: String
    var expires: TimeInterval
    var isPlaying: Bool?
    var seek: (positionMs: Int, at: TimeInterval)?
    var shuffle: Bool?
    var repeatMode: RepeatMode?
    var volume: Int?

    static func == (a: Self, b: Self) -> Bool {
        a.trackId == b.trackId && a.expires == b.expires && a.isPlaying == b.isPlaying
            && a.seek?.positionMs == b.seek?.positionMs && a.seek?.at == b.seek?.at
            && a.shuffle == b.shuffle && a.repeatMode == b.repeatMode && a.volume == b.volume
    }

    /// Overlays the still-unconfirmed changes on a fresh server snapshot.
    /// `local` is what the UI shows right now.
    func reconcile(_ server: NowPlaying, local: NowPlaying?, now: TimeInterval) -> NowPlaying {
        guard now < expires, server.trackId == trackId else { return server }
        var result = server
        if let isPlaying, server.isPlaying != isPlaying {
            result.isPlaying = isPlaying
            if let local {
                result.progressMs = local.position(at: now)
                result.capturedAt = now
            }
        }
        if let seek {
            let expected = seek.positionMs
                + (result.isPlaying ? Int((now - seek.at) * 1000) : 0)
            if abs(result.position(at: now) - expected) > 1_500 {
                result.progressMs = expected
                result.capturedAt = now
            }
        }
        if let shuffle { result.shuffle = shuffle }
        if let repeatMode { result.repeatMode = repeatMode }
        if let volume { result.device?.volumePercent = volume }
        return result
    }
}

/// A lightweight preview of the next track in the playback queue.
struct UpNext: Equatable {
    var title: String
    var artist: String
}

/// Drives the poll → extrapolate → highlight loop.
@MainActor
final class LyricsEngine {
    weak var delegate: LyricsEngineDelegate?

    private let client: SpotifyClient
    private let store = LyricsStore.shared
    init(client: SpotifyClient) { self.client = client }

    private(set) var nowPlaying: NowPlaying?
    private(set) var candidates: [LyricsResult] = []
    private(set) var candidateIndex = 0
    private(set) var currentLineIndex: Int?
    private(set) var isLoadingLyrics = false
    private(set) var isSuspended = false
    private(set) var state: LyricsEngineState = .stopped {
        didSet {
            guard state != oldValue else { return }
            delegate?.engineDidUpdateState(state)
        }
    }
    /// Lyric timing offset for the *current* track (ms), loaded from / saved to
    /// the store per song. Positive = show lyrics earlier.
    private(set) var currentOffsetMs = 0
    /// Correction found by auto-sync. Not saved with the song.
    private(set) var autoOffsetMs = 0
    var effectiveOffsetMs: Int { Settings.shared.globalOffsetMs + currentOffsetMs + autoOffsetMs }
    /// The next track in the Spotify queue, for the popover's "Up next" preview.
    private(set) var upNext: UpNext?
    private(set) var queue: [SpotifyClient.QueuedTrack] = []
    /// Whether the current track is in Liked Songs; nil while unknown.
    private(set) var isLiked: Bool?

    private var pending: PendingPlayback?
    private var likedTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var lastEndOfTrackPoll: TimeInterval = 0
    private var nothingSince: TimeInterval?
    private let nothingGrace: TimeInterval = 1.5
    /// Keeps a reported problem on screen although polling still succeeds.
    private var problemHeldUntil: TimeInterval = 0
    private let problemHoldTime: TimeInterval = 6
    private var pollTimer: Timer?
    private var tickTimer: Timer?
    private var lineTimer: Timer?
    private var lyricsFetchTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var fetchGeneration = 0
    private var lyricsRetryAt: TimeInterval?
    private var lyricsRetryDelay: TimeInterval = 15
    private var libraryProblemShown = false
    private var lastStatusText = ""
    private var running = false
    private var inFlightPrefetch: Set<String> = []
    private var isPolling = false
    private var pollAgainRequested = false
    private var lastSuccessfulPollAt: Date?
    private var lifecycleGeneration = 0

    // Auto-suspend after this long with playback stopped/paused.
    private let idleLimit: TimeInterval = 600   // 10 minutes
    private let idlePollInterval: TimeInterval = 120
    private let activeTickInterval: TimeInterval = 0.2
    private var notPlayingSince: TimeInterval?

    var current: LyricsResult? {
        candidates.indices.contains(candidateIndex) ? candidates[candidateIndex] : nil
    }
    var lines: [LyricLine] { current?.lines ?? [] }

    // MARK: Lifecycle

    func start() {
        guard !running else { return }
        lifecycleGeneration &+= 1
        running = true
        isSuspended = false
        notPlayingSince = nil
        state = .connecting
        scheduleTimers()
        Task { await poll() }
    }

    func stop() {
        lifecycleGeneration &+= 1
        running = false
        pollAgainRequested = false
        isSuspended = false
        notPlayingSince = nil
        lyricsFetchTask?.cancel()
        lyricsFetchTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        inFlightPrefetch.removeAll()
        invalidateTimers()
        likedTask?.cancel()
        settleTask?.cancel()
        pending = nil
        isLiked = nil
        nowPlaying = nil
        nothingSince = nil
        candidates = []
        currentLineIndex = nil
        upNext = nil
        queue = []
        state = .stopped
    }

    /// Back off after a long idle, but keep a slow poll alive so playback can
    /// wake syncing up automatically.
    private func suspend() {
        invalidateTimers()
        isSuspended = true
        notPlayingSince = nil
        // Suspension only disables the high-frequency work. Keep a lightweight
        // wake timer on the main run loop's common modes so it continues while
        // menus, popovers, or settings panels are tracking input. A successful
        // check with active playback switches back to the normal cadence in
        // `apply(_:)` below.
        schedulePollTimer(every: idlePollInterval)
        state = .suspended
        setStatus("⏸ lyrbar paused — click to resume")
        delegate?.engineDidLoadLyrics()
    }

    /// Manually resume syncing (from the menu / popover).
    func resume() {
        guard running else { return }
        isSuspended = false
        notPlayingSince = nil
        state = .connecting
        scheduleTimers()
        delegate?.engineDidLoadLyrics()
        Task { await poll() }
    }

    private func scheduleTimers() {
        invalidateTimers()
        schedulePollTimer(every: Double(Settings.shared.pollMs) / 1000.0)

        let timer = Timer(timeInterval: activeTickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    /// Schedules both normal playback polls and suspended wake checks in common
    /// run-loop modes. `Timer.scheduledTimer` uses only the default mode, which
    /// can defer checks indefinitely while AppKit is tracking menus or modal UI.
    private func schedulePollTimer(every interval: TimeInterval) {
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { await self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func invalidateTimers() {
        pollTimer?.invalidate(); pollTimer = nil
        tickTimer?.invalidate(); tickTimer = nil
        lineTimer?.invalidate(); lineTimer = nil
    }

    // MARK: Polling

    private func poll() async {
        guard running else { return }
        if isPolling {
            pollAgainRequested = true
            return
        }
        isPolling = true
        repeat {
            pollAgainRequested = false
            let generation = lifecycleGeneration
            await performPoll(generation: generation)
        } while pollAgainRequested && running
        isPolling = false
    }

    private func performPoll(generation: Int) async {
        do {
            let playback = try await client.currentlyPlaying()
            guard running, generation == lifecycleGeneration else { return }
            lastSuccessfulPollAt = Date()
            apply(playback.track, playsOther: playback.playsOther)
        } catch let e as AuthError {
            guard running, generation == lifecycleGeneration else { return }
            AppLog.auth.error("Playback authorization failed: \(String(describing: e), privacy: .private)")
            let issue = UserFacingIssue.from(e)
            state = .failed(issue)
            setStatus("⚠︎ \(issue.title)")
        } catch {
            guard running, generation == lifecycleGeneration else { return }
            AppLog.playback.error("Playback poll failed: \(Self.logCode(error), privacy: .public)")
            let issue = UserFacingIssue.from(error)
            state = .stale(lastUpdated: lastSuccessfulPollAt, issue: issue)
            // Lyrics keep running on the extrapolated position, so a problem is
            // shown beside the line instead of replacing it.
            if nowPlaying == nil { setStatus("⚠︎ \(issue.title) · retrying…") }
        }
    }

    /// Spotify forgets a paused player after a while. The song on display is
    /// still the one that Play continues, so it stays.
    nonisolated static func believable(_ server: NowPlaying?, playsOther: Bool, local: NowPlaying?) -> NowPlaying? {
        if server == nil, !playsOther, let local, !local.isPlaying { return local }
        return server
    }

    private func apply(_ snapshot: NowPlaying?, playsOther: Bool = false) {
        guard running else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        if let deadline = pending?.expires, uptime >= deadline { pending = nil }
        let snapshot = Self.believable(snapshot, playsOther: playsOther, local: nowPlaying)
        if snapshot == nil, nowPlaying != nil, !isSuspended {
            // Spotify can briefly report nothing between songs. Believe it when
            // it says so twice, instead of collapsing the menu bar item.
            let since = nothingSince ?? uptime
            nothingSince = since
            if uptime - since < nothingGrace {
                DispatchQueue.main.asyncAfter(deadline: .now() + nothingGrace) { [weak self] in
                    MainActor.assumeIsolated {
                        if self?.nothingSince != nil { self?.nudge() }
                    }
                }
                return
            }
        }
        nothingSince = nil
        let np = snapshot.map { server -> NowPlaying in
            if let pending { return pending.reconcile(server, local: nowPlaying, now: uptime) }
            guard let local = nowPlaying, local.trackId == server.trackId,
                  local.isPlaying, server.isPlaying else { return server }
            var smoothed = server
            smoothed.progressMs = LyricsTiming.smoothedPosition(
                server: server.position(at: uptime), local: local.position(at: uptime))
            smoothed.capturedAt = uptime
            return smoothed
        }
        // Idle tracking → auto-suspend after `idleLimit` of no active playback.
        let playing = np?.isPlaying == true || playsOther
        if playing {
            if isSuspended {
                isSuspended = false
                scheduleTimers()
                delegate?.engineDidLoadLyrics()
            }
            notPlayingSince = nil
        } else {
            // A slow wake-check should preserve the suspended presentation
            // until active playback actually returns.
            if isSuspended {
                state = .suspended
                setStatus("⏸ lyrbar paused — click to resume")
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            if let since = notPlayingSince {
                if now - since >= idleLimit { suspend(); return }
            } else {
                notPlayingSince = now
            }
        }

        guard let np else {
            nowPlaying = nil
            candidates = []
            currentLineIndex = nil
            isLiked = nil
            queue = []
            updateUpNext(from: nil)
            state = .idle
            setStatus("♪ lyrbar — nothing playing")
            delegate?.engineDidLoadLyrics()
            return
        }
        let trackChanged = (np.trackId != nowPlaying?.trackId)
        nowPlaying = np
        if trackChanged {
            lyricsRetryAt = nil
            lyricsRetryDelay = 15
            candidates = []
            candidateIndex = 0
            currentLineIndex = nil
            problemHeldUntil = 0
            upNext = nil   // refreshed by the next queue read; avoid showing a stale entry
            if queue.first?.id == np.trackId { queue.removeFirst() }
            pending = nil
            refreshLiked(for: np.trackId)
            state = .loadingLyrics(track: np.title)
            setStatus("♪ \(np.title) — \(np.artist)")
            delegate?.engineDidLoadLyrics()
            fetchLyrics(for: np)
        }
        if !trackChanged, !isLoadingLyrics, uptime >= problemHeldUntil {
            state = np.isPlaying ? .playing(track: np.title) : .paused(track: np.title)
        }
        if !trackChanged, let retryAt = lyricsRetryAt, uptime >= retryAt, !isLoadingLyrics {
            fetchLyrics(for: np)
        }
        tick()
        delegate?.engineDidUpdatePlayback()
    }

    // MARK: Lyrics fetch (store-backed)

    /// The providers could not be reached for the current song. Tried again
    /// while it plays, less and less often.
    var lyricsLookupFailed: Bool { lyricsRetryAt != nil }

    private func scheduleLyricsRetry() {
        lyricsRetryAt = ProcessInfo.processInfo.systemUptime + lyricsRetryDelay
        lyricsRetryDelay = min(300, lyricsRetryDelay * 2)
    }

    /// The library only saves work. Lyrics must not depend on it, so a problem
    /// with it is shown once and the lookup goes on without it.
    private func noteLibraryProblem(_ error: Error) {
        AppLog.lyrics.error("Lyrics library: \(String(describing: error), privacy: .private)")
        guard !libraryProblemShown else { return }
        libraryProblemShown = true
        report(error)
    }

    private func fetchLyrics(for np: NowPlaying, force: Bool = false) {
        lyricsFetchTask?.cancel()
        fetchGeneration += 1
        let gen = fetchGeneration
        let kind = Settings.shared.provider
        let query = np.query
        // Per-song offset travels with the track.
        do {
            currentOffsetMs = try store.offsetReportingErrors(np.trackId)
        } catch {
            currentOffsetMs = 0
            noteLibraryProblem(error)
        }
        lyricsRetryAt = nil

        if !force {
            do {
                // Instant path: lyrics already in the persistent library.
                if let entry = try store.entryReportingErrors(for: np.trackId,
                                                              provider: kind) {
                    candidates = entry.candidates
                    candidateIndex = min(max(0, entry.selected), candidates.count - 1)
                    currentLineIndex = nil
                    isLoadingLyrics = false
                    state = np.isPlaying ? .playing(track: np.title) : .paused(track: np.title)
                    delegate?.engineDidLoadLyrics()
                    tick()
                    prefetchUpcoming(kind: kind)
                    return
                }

                // A recent, successful provider miss is useful cache data too.
                // Avoid disclosing the same metadata on every track visit.
                if case .negativeFresh = try store.cacheStateReportingErrors(
                    for: np.trackId, provider: kind
                ) {
                    candidates = []
                    candidateIndex = 0
                    currentLineIndex = nil
                    isLoadingLyrics = false
                    state = np.isPlaying ? .playing(track: np.title) : .paused(track: np.title)
                    delegate?.engineDidLoadLyrics()
                    tick()
                    prefetchUpcoming(kind: kind)
                    return
                }
            } catch {
                noteLibraryProblem(error)
            }
        }

        isLoadingLyrics = true
        candidates = []
        candidateIndex = 0
        currentLineIndex = nil
        delegate?.engineDidLoadLyrics()

        lyricsFetchTask = Task {
            let excluded = (try? store.rejectedReportingErrors(np.trackId)) ?? []
            for await update in LyricsService.progressive(
                query, kind: kind, excludingFingerprints: excluded
            ) {
                guard !Task.isCancelled, running, gen == fetchGeneration,
                      nowPlaying?.trackId == np.trackId else { return }

                let rejected = (try? store.rejectedReportingErrors(np.trackId)) ?? []
                let results = update.candidates.filter {
                    !$0.isRejected(by: rejected)
                }

                if !results.isEmpty || update.isFinal {
                    candidates = results
                    candidateIndex = 0
                    currentLineIndex = nil
                    // A usable primary result can render immediately while an
                    // explicitly requested alternatives lookup continues.
                    isLoadingLyrics = results.isEmpty && !update.isFinal
                    delegate?.engineDidLoadLyrics()
                    tick()
                }

                guard update.isFinal else { continue }
                isLoadingLyrics = false

                // Only cache an empty result when providers answered normally;
                // an outage must remain retryable instead of becoming a miss, and
                // its fallback result must not become the permanent choice.
                if update.error == nil {
                    do {
                        try store.upsertReportingErrors(trackId: np.trackId,
                                                        query: query,
                                                        candidates: results,
                                                        selected: 0,
                                                        provider: kind)
                    } catch {
                        noteLibraryProblem(error)
                    }
                }

                if update.error != nil, results.isEmpty { scheduleLyricsRetry() }
                if let error = update.error, results.isEmpty {
                    report(error)
                } else {
                    state = np.isPlaying ? .playing(track: np.title) : .paused(track: np.title)
                }
                delegate?.engineDidLoadLyrics()
                tick()
                prefetchUpcoming(kind: kind)
            }
        }
    }

    private func prefetchUpcoming(kind: LyricsProviderKind) {
        prefetchTask?.cancel()
        inFlightPrefetch.removeAll()
        prefetchTask = Task {
            let queued = try? await client.upcoming(limit: Self.queueLimit)
            guard !Task.isCancelled, running else { return }
            applyQueue(queued ?? [])
            for track in (queued ?? []).prefix(3) {
                guard !inFlightPrefetch.contains(track.id) else { continue }
                let shouldFetch: Bool
                do {
                    shouldFetch = try store.shouldFetchLyricsReportingErrors(
                        track.id, provider: kind)
                } catch {
                    report(error)
                    return
                }
                guard shouldFetch else { continue }
                inFlightPrefetch.insert(track.id)
                do {
                    let res = try await LyricsService.resolveReportingErrors(
                        track.query, kind: kind)
                    guard !Task.isCancelled, running else {
                        inFlightPrefetch.remove(track.id)
                        return
                    }
                    let rejected = try store.rejectedReportingErrors(track.id)
                    let filtered = res.filter { !$0.isRejected(by: rejected) }
                    inFlightPrefetch.remove(track.id)
                    // A successful empty response participates in the negative
                    // cache, preventing repeated background disclosure.
                    try store.upsertReportingErrors(trackId: track.id,
                                                    query: track.query,
                                                    candidates: filtered,
                                                    selected: 0,
                                                    provider: kind)
                } catch is CancellationError {
                    inFlightPrefetch.remove(track.id)
                    return
                } catch {
                    inFlightPrefetch.remove(track.id)
                    AppLog.lyrics.error("Prefetch failed: \(String(describing: error), privacy: .private)")
                }
            }
        }
    }

    private static let queueLimit = 20

    private func applyQueue(_ tracks: [SpotifyClient.QueuedTrack]) {
        queue = tracks
        updateUpNext(from: tracks.first)
        delegate?.engineDidUpdatePlayback()
    }

    /// Re-reads the queue, e.g. when the user opens it.
    func refreshQueue() {
        guard running, nowPlaying != nil else { return }
        let generation = lifecycleGeneration
        Task {
            guard let tracks = try? await client.upcoming(limit: Self.queueLimit),
                  generation == lifecycleGeneration, nowPlaying != nil else { return }
            applyQueue(tracks)
        }
    }

    // MARK: Liked Songs

    private func refreshLiked(for trackId: String) {
        likedTask?.cancel()
        isLiked = nil
        likedTask = Task {
            // An unknown state only dims the heart; it is not worth an error.
            guard let liked = try? await client.isLiked(trackId),
                  !Task.isCancelled, nowPlaying?.trackId == trackId else { return }
            isLiked = liked
            delegate?.engineDidUpdatePlayback()
        }
    }

    func setLikedLocally(_ liked: Bool, trackId: String) {
        guard nowPlaying?.trackId == trackId else { return }
        likedTask?.cancel()
        isLiked = liked
        delegate?.engineDidUpdatePlayback()
    }

    // MARK: Immediate feedback

    /// Shows a user's change at once and protects it from polls that were
    /// answered before Spotify caught up.
    private func expect(_ change: (inout NowPlaying, inout PendingPlayback, TimeInterval) -> Void) {
        guard var np = nowPlaying else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var next = pending ?? PendingPlayback(trackId: np.trackId, expires: 0)
        next.expires = now + PendingPlayback.gracePeriod
        change(&np, &next, now)
        pending = next
        nowPlaying = np
        if !isLoadingLyrics, !state.isProblem {
            state = np.isPlaying ? .playing(track: np.title) : .paused(track: np.title)
        }
        tick()
        delegate?.engineDidUpdatePlayback()
    }

    func expectPlaying(_ playing: Bool) {
        expect { np, pending, now in
            np.progressMs = np.position(at: now)
            np.capturedAt = now
            np.isPlaying = playing
            pending.isPlaying = playing
        }
    }

    func expectSeek(to milliseconds: Int) {
        expect { np, pending, now in
            np.progressMs = min(max(0, milliseconds), np.durationMs)
            np.capturedAt = now
            pending.seek = (np.progressMs, now)
        }
    }

    func expectShuffle(_ enabled: Bool) {
        expect { np, pending, _ in np.shuffle = enabled; pending.shuffle = enabled }
    }

    func expectRepeat(_ mode: RepeatMode) {
        expect { np, pending, _ in np.repeatMode = mode; pending.repeatMode = mode }
    }

    func expectVolume(_ percent: Int) {
        expect { np, pending, _ in np.device?.volumePercent = percent; pending.volume = percent }
    }

    /// A command failed: drop the assumptions and show the server's truth.
    func discardExpectations() {
        pending = nil
        nudge()
    }

    /// Spotify answers a command before its own state reflects it, so check
    /// shortly after and once more instead of immediately.
    func settle() {
        settleTask?.cancel()
        settleTask = Task {
            for delay in [350, 1_100] as [UInt64] {
                try? await Task.sleep(nanoseconds: delay * 1_000_000)
                guard !Task.isCancelled else { return }
                await poll()
            }
        }
    }

    private func updateUpNext(from track: SpotifyClient.QueuedTrack?) {
        let next = track.map { UpNext(title: $0.query.title, artist: $0.query.artist) }
        guard next != upNext else { return }
        upNext = next
        delegate?.engineDidUpdateUpNext(next)
    }

    // MARK: Extrapolation + highlight

    /// Estimated playback position in ms, including the user offset.
    func position() -> Int {
        guard let np = nowPlaying else { return 0 }
        return np.position(at: ProcessInfo.processInfo.systemUptime) + effectiveOffsetMs
    }

    /// True playback position (no lyric offset) — for the transport/progress UI.
    func playbackPosition() -> Int { position() - effectiveOffsetMs }

    /// How long the current line is on display, in the same timeline as
    /// `position()`. Paces the panning in the menu bar.
    func currentLineDisplayWindow() -> (startMs: Int, endMs: Int)? {
        currentLineWindow { LyricsTiming.displayStart(
            of: $0, in: lines, leadMs: Settings.shared.lyricLeadMs) }
    }

    /// From when the current line is sung. This starts after it is displayed.
    func currentLineSingingWindow() -> (startMs: Int, endMs: Int)? {
        currentLineWindow { lines[$0].timeMs }
    }

    private func currentLineWindow(start: (Int) -> Int) -> (startMs: Int, endMs: Int)? {
        guard let np = nowPlaying, let idx = currentLineIndex,
              lines.indices.contains(idx) else { return nil }
        let startMs = start(idx)
        let endMs = lines.indices.contains(idx + 1)
            ? start(idx + 1) : np.durationMs + effectiveOffsetMs
        return endMs > startMs ? (startMs, endMs) : nil
    }

    /// Force an immediate poll (e.g. right after a transport command) so the UI
    /// reflects the new playback state without waiting for the next tick.
    func nudge() { Task { await poll() } }

    /// "Check Again" while Spotify says that nothing is playing. Asking once more
    /// gives the same answer if Spotify lost track of its player, so wake that first.
    func searchAgain() {
        guard running, nowPlaying == nil else { return nudge() }
        Task {
            do { try await client.reviveSession() }
            catch { AppLog.playback.error("Reactivation failed: \(Self.logCode(error), privacy: .public)") }
            settle()
        }
    }

    nonisolated static func logCode(_ error: Error) -> String {
        (error as? SpotifyError)?.logCode ?? String(describing: type(of: error))
    }

    /// Re-render the current status after a temporary activity such as a
    /// library import finishes, without waiting for the next poll.
    func refreshPresentation() {
        lastStatusText = ""   // something else may have been shown meanwhile
        tick()
        delegate?.engineDidUpdateState(state)
    }

    /// The user moved on, so a previous action's failure no longer matters.
    func clearReportedProblem() {
        problemHeldUntil = 0
        guard state.isProblem, !isLoadingLyrics, let np = nowPlaying else { return }
        state = np.isPlaying ? .playing(track: np.title) : .paused(track: np.title)
    }

    /// Presents an actionable, typed failure in both the menu bar and popover.
    /// A successful subsequent poll naturally clears transient action errors.
    func report(_ error: Error) {
        guard !(error is CancellationError) else { return }
        let issue = UserFacingIssue.from(error)
        problemHeldUntil = ProcessInfo.processInfo.systemUptime + problemHoldTime
        if nowPlaying == nil || issue.category == .authentication {
            state = .failed(issue)
        } else {
            state = .stale(lastUpdated: lastSuccessfulPollAt, issue: issue)
        }
        if nowPlaying == nil { setStatus("⚠︎ \(issue.title)") }
    }

    private func tick() {
        guard let np = nowPlaying else { return }
        let lines = self.lines
        pollAtEndOfTrack(np)

        guard !lines.isEmpty else {
            if isLoadingLyrics {
                setStatus("♪ \(np.title) — \(np.artist)  (loading…)")
            } else if current?.plain != nil, current?.synced == false {
                setStatus("♪ \(np.title) — \(np.artist)  (no synced lyrics)")
            } else {
                setStatus("♪ \(np.title) — \(np.artist)")
            }
            return
        }

        let pos = position()
        let leadMs = Settings.shared.lyricLeadMs
        let idx = LyricsTiming.steadyLineIndex(
            LyricsTiming.displayLineIndex(at: pos, in: lines, leadMs: leadMs),
            current: currentLineIndex, at: pos, in: lines, leadMs: leadMs)
        if np.isPlaying { scheduleLineChange(after: idx, from: pos, leadMs: leadMs) }
        let lineChanged = idx != currentLineIndex
        if lineChanged {
            currentLineIndex = idx
            delegate?.engineDidChangeCurrentLine(idx)
        }
        if let idx, lines.indices.contains(idx) {
            let text = lines[idx].text.isEmpty ? "♪" : lines[idx].text
            // Consecutive lines can share the same words; each one still has to
            // restart the menu bar's panning.
            setStatus(text, force: lineChanged)
        } else {
            setStatus("♪ \(np.title)")   // before the first lyric line
        }
    }

    /// The regular tick would notice a new line up to 0.2 seconds late.
    private func scheduleLineChange(after index: Int?, from position: Int, leadMs: Int) {
        lineTimer?.invalidate()
        lineTimer = nil
        let next = (index ?? -1) + 1
        guard running, lines.indices.contains(next) else { return }
        let wait = Double(LyricsTiming.displayStart(of: next, in: lines, leadMs: leadMs) - position) / 1000
        guard wait > 0, wait < activeTickInterval else { return }
        let timer = Timer(timeInterval: wait + 0.002, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        lineTimer = timer
    }

    /// The regular poll can be seconds away when a song runs out, so ask as
    /// soon as the extrapolated position passes the end.
    private func pollAtEndOfTrack(_ np: NowPlaying) {
        let now = ProcessInfo.processInfo.systemUptime
        guard running, np.isPlaying, np.durationMs > 0,
              np.position(at: now) >= np.durationMs + 250,
              now - lastEndOfTrackPoll > 1.2 else { return }
        lastEndOfTrackPoll = now
        nudge()
    }

    private func setStatus(_ text: String, force: Bool = false) {
        guard force || text != lastStatusText else { return }
        lastStatusText = text
        delegate?.engineDidUpdateStatusText(text)
    }

    // MARK: User actions

    /// Cycle to the next candidate lyric set (when the current one is wrong).
    func cycleCandidate() {
        guard candidates.count > 1 else { return }
        _ = selectCandidate(at: (candidateIndex + 1) % candidates.count)
    }

    /// Selects a match by identity. The song or the order of the matches may
    /// have changed since the user was shown the list.
    @discardableResult
    func selectCandidate(fingerprint: String, trackID: String) -> Bool {
        guard nowPlaying?.trackId == trackID,
              let index = candidates.firstIndex(where: { $0.fingerprint == fingerprint }) else { return false }
        return selectCandidate(at: index)
    }

    /// Selects the exact result chosen in the match picker.
    @discardableResult
    func selectCandidate(at index: Int) -> Bool {
        guard candidates.indices.contains(index) else { return false }
        let previousIndex = candidateIndex
        candidateIndex = index
        currentLineIndex = nil
        if let id = nowPlaying?.trackId {
            do {
                try store.setSelectedReportingErrors(
                    id, index: candidateIndex, provider: Settings.shared.provider)
            } catch {
                candidateIndex = previousIndex
                report(error)
                return false
            }
        }
        delegate?.engineDidLoadLyrics()
        tick()
        return true
    }

    /// Exclude the currently shown wrong match. The full candidate is retained
    /// in rejection history so this action can be undone locally.
    @discardableResult
    func trashCurrent() -> Bool {
        guard let np = nowPlaying, let cur = current else { return false }
        do {
            try store.rejectReportingErrors(np.trackId,
                                             fingerprint: cur.fingerprint,
                                             candidate: cur)
        } catch {
            report(error)
            return false
        }
        candidates.remove(at: candidateIndex)
        if candidateIndex >= candidates.count { candidateIndex = max(0, candidates.count - 1) }
        currentLineIndex = nil
        if !candidates.isEmpty {
            do {
                try store.setSelectedReportingErrors(
                    np.trackId, index: candidateIndex,
                    provider: Settings.shared.provider)
            } catch {
                report(error)
            }
        }
        delegate?.engineDidLoadLyrics()
        tick()
        // Nothing left? Try to find an alternative that isn't rejected.
        if candidates.isEmpty { fetchLyrics(for: np, force: true) }
        return true
    }

    /// Restores a rejected candidate without requiring another provider call.
    @discardableResult
    func restoreRejected(trackID: String, fingerprint: String) -> Bool {
        guard nowPlaying?.trackId == trackID else { return false }
        lyricsFetchTask?.cancel()
        fetchGeneration &+= 1
        do {
            guard let np = nowPlaying else { return false }
            guard let restored = try store.restoreRejectedReportingErrors(
                trackID, fingerprint: fingerprint, fallbackQuery: np.query,
                provider: Settings.shared.provider) else { return false }
            if let index = candidates.firstIndex(where: {
                $0.fingerprint == restored.fingerprint
            }) {
                candidateIndex = index
            } else {
                candidates.append(restored)
                candidateIndex = candidates.count - 1
            }
            var selectionError: Error?
            do {
                try store.setSelectedReportingErrors(
                    trackID, index: candidateIndex,
                    provider: Settings.shared.provider)
            } catch {
                // The restore itself already committed; keep the recovered
                // candidate visible and surface only the preference-save issue.
                selectionError = error
            }
            currentLineIndex = nil
            isLoadingLyrics = false
            state = np.isPlaying ? .playing(track: np.title) : .paused(track: np.title)
            delegate?.engineDidLoadLyrics()
            tick()
            if let selectionError { report(selectionError) }
            return true
        } catch {
            report(error)
            return false
        }
    }

    /// Set the lyric offset for the current track and persist it per song.
    func setOffset(_ ms: Int) {
        guard let id = nowPlaying?.trackId else { return }
        currentOffsetMs = min(max(ms, -5000), 5000)
        do {
            try store.setOffsetReportingErrors(id, ms: currentOffsetMs)
        } catch {
            report(error)
        }
        tick()
    }

    func setAutoOffset(_ ms: Int) {
        guard ms != autoOffsetMs else { return }
        autoOffsetMs = ms
        if running { tick() }
    }

    func setGlobalOffset(_ ms: Int) {
        Settings.shared.globalOffsetMs = ms
        tick()
    }

    func reload() {
        lyricsFetchTask?.cancel()
        prefetchTask?.cancel()
        inFlightPrefetch.removeAll()
        if let np = nowPlaying { fetchLyrics(for: np, force: true) }
    }

    /// Establishes a cancellation/generation barrier before destructive local
    /// data operations. The currently rendered lyrics may remain on screen,
    /// but no provider request started before the clear can write them back.
    func prepareForLibraryClear() {
        lyricsFetchTask?.cancel()
        lyricsFetchTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        fetchGeneration &+= 1
        inFlightPrefetch.removeAll()
        isLoadingLyrics = false
    }

    /// Rebuilds the current candidate list after a local restore without
    /// replacing that restored data with a provider response.
    func refreshFromStore() {
        guard let np = nowPlaying else { return }
        do {
            guard let entry = try store.entryReportingErrors(
                for: np.trackId, provider: Settings.shared.provider
            ) else { return }
            candidates = entry.candidates
            candidateIndex = min(max(0, entry.selected), candidates.count - 1)
            currentOffsetMs = entry.offsetMs
            currentLineIndex = nil
            isLoadingLyrics = false
            state = np.isPlaying ? .playing(track: np.title) : .paused(track: np.title)
            delegate?.engineDidLoadLyrics()
            tick()
        } catch {
            report(error)
        }
    }
}
