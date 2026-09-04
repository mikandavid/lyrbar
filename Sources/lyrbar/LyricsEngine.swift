import Foundation

@MainActor
protocol LyricsEngineDelegate: AnyObject {
    func engineDidUpdateStatusText(_ text: String)
    func engineDidLoadLyrics()                 // candidate set changed → rebuild popover
    func engineDidChangeCurrentLine(_ index: Int?)
    func engineDidUpdateUpNext(_ upNext: UpNext?)   // queue preview changed
    func engineDidUpdateState(_ state: LyricsEngineState)
}

extension LyricsEngineDelegate {
    func engineDidUpdateState(_ state: LyricsEngineState) {}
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
    var effectiveOffsetMs: Int { Settings.shared.globalOffsetMs + currentOffsetMs }
    /// The next track in the Spotify queue, for the popover's "Up next" preview.
    private(set) var upNext: UpNext?

    private var pollTimer: Timer?
    private var tickTimer: Timer?
    private var lyricsFetchTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var fetchGeneration = 0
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
        nowPlaying = nil
        candidates = []
        currentLineIndex = nil
        upNext = nil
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
            let np = try await client.currentlyPlaying()
            guard running, generation == lifecycleGeneration else { return }
            lastSuccessfulPollAt = Date()
            apply(np)
        } catch let e as AuthError {
            guard running, generation == lifecycleGeneration else { return }
            AppLog.auth.error("Playback authorization failed: \(String(describing: e), privacy: .private)")
            let issue = UserFacingIssue.from(e)
            state = .failed(issue)
            setStatus("⚠︎ \(issue.title)")
        } catch {
            guard running, generation == lifecycleGeneration else { return }
            AppLog.playback.error("Playback poll failed: \(String(describing: error), privacy: .private)")
            let issue = UserFacingIssue.from(error)
            state = .stale(lastUpdated: lastSuccessfulPollAt, issue: issue)
            setStatus("⚠︎ \(issue.title) · retrying…")
        }
    }

    private func apply(_ np: NowPlaying?) {
        guard running else { return }
        // Idle tracking → auto-suspend after `idleLimit` of no active playback.
        let playing = (np?.isPlaying == true)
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
            updateUpNext(from: nil)
            state = .idle
            setStatus("♪ lyrbar — nothing playing")
            delegate?.engineDidLoadLyrics()
            return
        }
        let trackChanged = (np.trackId != nowPlaying?.trackId)
        nowPlaying = np
        if trackChanged {
            candidates = []
            candidateIndex = 0
            currentLineIndex = nil
            upNext = nil   // refreshed by the next queue read; avoid showing a stale entry
            state = .loadingLyrics(track: np.title)
            setStatus("♪ \(np.title) — \(np.artist)")
            delegate?.engineDidLoadLyrics()
            fetchLyrics(for: np)
        }
        if !trackChanged, !isLoadingLyrics {
            state = np.isPlaying ? .playing(track: np.title) : .paused(track: np.title)
        }
        tick()
    }

    // MARK: Lyrics fetch (store-backed)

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
            failLyricsLoad(error)
            return
        }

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
                failLyricsLoad(error)
                return
            }
        }

        isLoadingLyrics = true
        candidates = []
        candidateIndex = 0
        currentLineIndex = nil
        delegate?.engineDidLoadLyrics()

        lyricsFetchTask = Task {
            let excluded: Set<String>
            do {
                excluded = try store.rejectedReportingErrors(np.trackId)
            } catch {
                failLyricsLoad(error)
                return
            }
            for await update in LyricsService.progressive(
                query, kind: kind, excludingFingerprints: excluded
            ) {
                guard !Task.isCancelled, running, gen == fetchGeneration,
                      nowPlaying?.trackId == np.trackId else { return }

                let rejected: Set<String>
                do {
                    rejected = try store.rejectedReportingErrors(np.trackId)
                } catch {
                    failLyricsLoad(error)
                    return
                }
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
                // an outage must remain retryable instead of becoming a miss.
                if update.error == nil || !results.isEmpty {
                    do {
                        try store.upsertReportingErrors(trackId: np.trackId,
                                                        query: query,
                                                        candidates: results,
                                                        selected: 0,
                                                        provider: kind)
                    } catch {
                        report(error)
                        return
                    }
                }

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

    private func failLyricsLoad(_ error: Error) {
        isLoadingLyrics = false
        candidates = []
        candidateIndex = 0
        currentLineIndex = nil
        delegate?.engineDidLoadLyrics()
        report(error)
    }

    private func prefetchUpcoming(kind: LyricsProviderKind) {
        prefetchTask?.cancel()
        inFlightPrefetch.removeAll()
        prefetchTask = Task {
            let upcoming = (try? await client.upcoming(limit: 3)) ?? []
            guard !Task.isCancelled, running else { return }
            updateUpNext(from: upcoming.first)
            for track in upcoming {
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
        var pos = np.progressMs
        if np.isPlaying {
            let elapsed = (ProcessInfo.processInfo.systemUptime - np.capturedAt) * 1000.0
            pos += Int(elapsed)
        }
        return pos + effectiveOffsetMs
    }

    /// True playback position (no lyric offset) — for the transport/progress UI.
    func playbackPosition() -> Int { position() - effectiveOffsetMs }

    /// Current lyric line's display window in the same timeline as `position()`.
    /// The UI uses this to pace overflow scrolling without owning lyric timing.
    func currentLineDisplayWindow() -> (startMs: Int, endMs: Int)? {
        guard
            let np = nowPlaying,
            let idx = currentLineIndex,
            lines.indices.contains(idx)
        else { return nil }

        let startMs = lines[idx].timeMs
        let endMs: Int
        if lines.indices.contains(idx + 1) {
            endMs = lines[idx + 1].timeMs
        } else {
            endMs = np.durationMs + effectiveOffsetMs
        }
        guard endMs > startMs else { return nil }
        return (startMs, endMs)
    }

    /// Force an immediate poll (e.g. right after a transport command) so the UI
    /// reflects the new playback state without waiting for the next tick.
    func nudge() { Task { await poll() } }

    /// Re-render the current status after a temporary activity such as a
    /// library import finishes, without waiting for the next poll.
    func refreshPresentation() {
        tick()
        delegate?.engineDidUpdateState(state)
    }

    /// Presents an actionable, typed failure in both the menu bar and popover.
    /// A successful subsequent poll naturally clears transient action errors.
    func report(_ error: Error) {
        guard !(error is CancellationError) else { return }
        let issue = UserFacingIssue.from(error)
        if nowPlaying == nil || issue.category == .authentication {
            state = .failed(issue)
        } else {
            state = .stale(lastUpdated: lastSuccessfulPollAt, issue: issue)
        }
        setStatus("⚠︎ \(issue.title)")
    }

    private func tick() {
        guard let np = nowPlaying else { return }
        let lines = self.lines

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
        let idx = LyricsTiming.currentLineIndex(at: pos, in: lines)
        if idx != currentLineIndex {
            currentLineIndex = idx
            delegate?.engineDidChangeCurrentLine(idx)
        }
        if let idx, lines.indices.contains(idx) {
            let text = lines[idx].text.isEmpty ? "♪" : lines[idx].text
            setStatus(text)
        } else {
            setStatus("♪ \(np.title)")   // before the first lyric line
        }
    }

    private func setStatus(_ text: String) {
        guard text != lastStatusText else { return }
        lastStatusText = text
        delegate?.engineDidUpdateStatusText(text)
    }

    // MARK: User actions

    /// Cycle to the next candidate lyric set (when the current one is wrong).
    func cycleCandidate() {
        guard candidates.count > 1 else { return }
        _ = selectCandidate(at: (candidateIndex + 1) % candidates.count)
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
