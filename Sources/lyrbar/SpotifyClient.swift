import Foundation

enum SpotifyError: LocalizedError {
    case http(Int, String)
    case invalidResponse
    case network(String)
    case unauthorized
    case forbidden(String)
    case premiumRequired
    case quotaExceeded
    case noActiveDevice
    case rateLimited(retryAfter: TimeInterval)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .http(let code, let message):
            return "Spotify API error \(code): \(message)"
        case .invalidResponse:
            return "Spotify returned an invalid response."
        case .network(let message):
            return "Could not reach Spotify: \(message)"
        case .unauthorized:
            return "Spotify authorization expired. Reconnect your account."
        case .forbidden(let message):
            return message.isEmpty ? "Spotify denied this action." : message
        case .premiumRequired:
            return "Spotify Premium is required to use the Spotify Web API."
        case .quotaExceeded:
            return "This Spotify developer account has reached its shared API quota."
        case .noActiveDevice:
            return "No active Spotify device. Start Spotify on a device and try again."
        case .rateLimited(let retryAfter):
            return "Spotify is busy. Try again in \(waitDescription(retryAfter))."
        case .decoding(let message):
            return "Spotify returned data Lyrbar could not read: \(message)"
        }
    }

    /// Player commands have no other reason to be "not found".
    var meansNoActiveDevice: Bool {
        switch self {
        case .noActiveDevice, .http(404, _): return true
        default: return false
        }
    }

    /// For the log: what went wrong, without anything personal.
    var logCode: String {
        switch self {
        case .http(let status, _): return "http \(status)"
        case .invalidResponse: return "invalid response"
        case .network: return "network"
        case .unauthorized: return "unauthorized"
        case .forbidden: return "forbidden"
        case .premiumRequired: return "premium required"
        case .quotaExceeded: return "quota exceeded"
        case .noActiveDevice: return "no active device"
        case .rateLimited: return "rate limited"
        case .decoding: return "decoding"
        }
    }
}

actor SpotifyRateGate {
    static let shared = SpotifyRateGate()
    private var nextAllowed = Date.distantPast

    /// Longer waits fail right away, so the reason can be shown and a button
    /// pressed now does not take effect a minute later.
    @TaskLocal static var patience: TimeInterval = 5

    func wait(isCommand: Bool) async throws {
        let delay = nextAllowed.timeIntervalSinceNow
        if delay > (isCommand ? 1 : Self.patience) {
            throw SpotifyError.rateLimited(retryAfter: delay)
        }
        if delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    func deferRequests(by delay: TimeInterval) {
        nextAllowed = max(nextAllowed, Date().addingTimeInterval(delay))
    }
}

/// Thin wrapper over the Spotify Web API endpoints lyrbar needs.
final class SpotifyClient {
    private let auth: SpotifyAuth
    init(auth: SpotifyAuth) { self.auth = auth }

    /// Where music was last seen playing. Spotify forgets which device is active
    /// after a while, although it still knows the device itself.
    private let lastDevice = LastDevice()

    private actor LastDevice {
        private(set) var value: PlaybackDevice?
        func remember(_ device: PlaybackDevice) { value = device }
    }

    private struct APIResponse {
        var data: Data
        var status: Int
        /// Best guess of when Spotify answered: halfway between asking and
        /// hearing back. Using the arrival time makes lyrics late by the way back.
        var answeredAt: TimeInterval
    }

    private func perform(_ request: URLRequest, allowing allowedStatuses: Set<Int> = [],
                         maxRetries: Int = 2) async throws -> APIResponse {
        var attempt = 0
        // Retrying a skip command after a lost response can advance twice.
        // GET and PUT requests used here are safe to repeat; POST is not.
        let mayRetryNetworkFailure = request.httpMethod == nil
            || request.httpMethod == "GET" || request.httpMethod == "PUT"
        let isCommand = request.httpMethod != nil && request.httpMethod != "GET"
        var refusedToken: String?
        while true {
            try Task.checkCancellation()
            try await SpotifyRateGate.shared.wait(isCommand: isCommand)
            let token = try await auth.validAccessToken(refusing: refusedToken)
            var request = request
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            do {
                let askedAt = ProcessInfo.processInfo.systemUptime
                let (data, response) = try await AppNetwork.session.data(for: request)
                let receivedAt = ProcessInfo.processInfo.systemUptime
                guard let http = response as? HTTPURLResponse else {
                    throw SpotifyError.invalidResponse
                }
                if (200...299).contains(http.statusCode)
                    || allowedStatuses.contains(http.statusCode) {
                    return APIResponse(
                        data: data, status: http.statusCode,
                        answeredAt: receivedAt - min(0.5, (receivedAt - askedAt) / 2))
                }
                if http.statusCode == 401, refusedToken == nil {
                    refusedToken = token
                    continue
                }
                if http.statusCode == 429 {
                    if case .quotaExceeded = classifySpotifyError(
                        status: http.statusCode, data: data
                    ) {
                        throw SpotifyError.quotaExceeded
                    }
                    let delay = spotifyRetryDelay(http, attempt: attempt)
                    await SpotifyRateGate.shared.deferRequests(by: delay)
                    if !isCommand, delay <= SpotifyRateGate.patience, attempt < maxRetries {
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        attempt += 1
                        continue
                    }
                    throw SpotifyError.rateLimited(retryAfter: delay)
                }
                if mayRetryNetworkFailure, (500...599).contains(http.statusCode),
                   attempt < maxRetries {
                    let delay = min(4, 0.5 * pow(2, Double(attempt)))
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    attempt += 1
                    continue
                }
                throw classifySpotifyError(status: http.statusCode, data: data)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as SpotifyError {
                throw error
            } catch let error as AuthError {
                throw error
            } catch {
                if mayRetryNetworkFailure, attempt < maxRetries, spotifyTransient(error) {
                    let delay = min(4, 0.5 * pow(2, Double(attempt)))
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    attempt += 1
                    continue
                }
                throw SpotifyError.network(error.localizedDescription)
            }
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw SpotifyError.decoding(error.localizedDescription) }
    }

    private struct PlaybackState: Decodable {
        struct Item: Decodable {
            struct Artist: Decodable { var name: String }
            struct Album: Decodable {
                struct Img: Decodable { var url: String; var width: Int? }
                var name: String
                var images: [Img]?
            }
            var id: String?
            var name: String
            var artists: [Artist]
            var album: Album
            var duration_ms: Int
        }
        struct Device: Decodable {
            var id: String?
            var name: String?
            var type: String?
            var volume_percent: Int?
            var supports_volume: Bool?
        }
        var is_playing: Bool
        var progress_ms: Int?
        var item: Item?
        var device: Device?
        var shuffle_state: Bool?
        var repeat_state: String?
    }

    /// Fetches the full playback state, or nil when nothing is playing
    /// (HTTP 204) or only an ad / non-track is active.
    /// `playsOther` is true while a podcast, a local file, or an ad plays.
    func currentlyPlaying() async throws -> (track: NowPlaying?, playsOther: Bool) {
        var req = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player")!)
        req.timeoutInterval = 10
        let response = try await perform(req, allowing: [204])
        if response.status == 204 { return (nil, false) }
        let track = try Self.nowPlaying(from: response.data, capturedAt: response.answeredAt)
        if let device = track?.device { await lastDevice.remember(device) }
        return (track, track == nil && Self.isPlaying(response.data))
    }

    static func isPlaying(_ data: Data) -> Bool {
        (try? JSONDecoder().decode(PlaybackState.self, from: data))?.is_playing ?? false
    }

    static func nowPlaying(from data: Data, capturedAt: TimeInterval) throws -> NowPlaying? {
        let cp: PlaybackState
        do { cp = try JSONDecoder().decode(PlaybackState.self, from: data) }
        catch { throw SpotifyError.decoding(error.localizedDescription) }
        guard let item = cp.item, let id = item.id else { return nil }

        // Pick the artwork closest to the size we render (~160px).
        let art = Self.artworkURL((item.album.images ?? []).map { ($0.url, $0.width) },
                                  closestTo: 160)

        return NowPlaying(
            trackId: id,
            title: item.name,
            artist: item.artists.map(\.name).joined(separator: ", "),
            album: item.album.name,
            durationMs: item.duration_ms,
            progressMs: cp.progress_ms ?? 0,
            isPlaying: cp.is_playing,
            artworkURL: art,
            capturedAt: capturedAt,
            shuffle: cp.shuffle_state ?? false,
            repeatMode: RepeatMode(rawValue: cp.repeat_state ?? "") ?? .off,
            device: cp.device.map {
                PlaybackDevice(id: $0.id, name: $0.name ?? "Spotify", type: $0.type ?? "",
                               volumePercent: $0.volume_percent,
                               supportsVolume: $0.supports_volume ?? ($0.volume_percent != nil))
            }
        )
    }

    private static func artworkURL(_ images: [(url: String, width: Int?)],
                                   closestTo size: Int) -> String? {
        images.min(by: { abs(($0.width ?? 0) - size) < abs(($1.width ?? 0) - size) })?.url
    }

    struct QueuedTrack {
        let id: String
        let query: TrackQuery
        var artworkURL: String? = nil
    }

    private struct QueueResp: Decodable {
        struct QItem: Decodable {
            struct Artist: Decodable { var name: String }
            struct Album: Decodable {
                struct Img: Decodable { var url: String; var width: Int? }
                var name: String
                var images: [Img]?
            }
            var id: String?
            var name: String?
            var artists: [Artist]?
            var album: Album?
            var duration_ms: Int?
        }
        var queue: [QItem]?
    }

    /// The next few items in the playback queue, used to pre-load lyrics so the
    /// next track's words are ready the instant it starts.
    func upcoming(limit: Int) async throws -> [QueuedTrack] {
        var req = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player/queue")!)
        req.timeoutInterval = 10
        let response = try await perform(req)
        let q = try decode(QueueResp.self, from: response.data)
        var out: [QueuedTrack] = []
        for item in (q.queue ?? []) {
            guard let id = item.id, let name = item.name,
                  let artists = item.artists, !artists.isEmpty else { continue }
            out.append(QueuedTrack(id: id, query: TrackQuery(
                title: name,
                artist: artists.map(\.name).joined(separator: ", "),
                album: item.album?.name ?? "",
                durationSec: (item.duration_ms ?? 0) / 1000),
                artworkURL: Self.artworkURL(
                    (item.album?.images ?? []).map { ($0.url, $0.width) }, closestTo: 64)))
            if out.count >= limit { break }
        }
        return out
    }

    // MARK: Library sources (for building the offline lyrics library)

    private struct APITrack: Decodable {
        struct Artist: Decodable { var name: String }
        struct Album: Decodable { var name: String }
        var id: String?
        var name: String?
        var artists: [Artist]?
        var album: Album?
        var duration_ms: Int?

        var queued: QueuedTrack? {
            guard let id, let name, let artists, !artists.isEmpty else { return nil }
            return QueuedTrack(id: id, query: TrackQuery(
                title: name,
                artist: artists.map(\.name).joined(separator: ", "),
                album: album?.name ?? "",
                durationSec: (duration_ms ?? 0) / 1000))
        }
    }
    private struct ItemsResp: Decodable { var items: [APITrack]? }
    private struct WrappedResp: Decodable {
        struct Wrap: Decodable {
            var track: APITrack?
            var item: APITrack?
            var resolved: APITrack? { item ?? track }
        }
        var items: [Wrap]?
    }

    private func authedGET(_ url: URL) async throws -> Data {
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        return try await perform(req).data
    }

    /// Top tracks for an affinity window: short_term (~4wk), medium_term (~6mo),
    /// long_term (~1yr). The closest the API gets to "my last year".
    func topTracks(timeRange: String, limit: Int = 50) async throws -> [QueuedTrack] {
        var c = URLComponents(string: "https://api.spotify.com/v1/me/top/tracks")!
        c.queryItems = [.init(name: "time_range", value: timeRange), .init(name: "limit", value: String(limit))]
        let data = try await authedGET(c.url!)
        return (try decode(ItemsResp.self, from: data).items ?? []).compactMap(\.queued)
    }

    struct QueuedTrackPage {
        let tracks: [QueuedTrack]
        /// Number of raw Spotify items consumed, including unavailable/local
        /// entries that cannot become lyric queries.
        let rawItemCount: Int
    }

    struct TrackScan {
        let tracks: [QueuedTrack]
        let rawItemCount: Int
        let nextOffset: Int
        let reachedEnd: Bool
    }

    struct SavedAlbumScan {
        let tracks: [QueuedTrack]
        let rawTrackCount: Int
        let nextAlbumOffset: Int
        let nextTrackOffset: Int
        let reachedEnd: Bool
    }

    /// One page of the user's Liked Songs. Cursor advancement must use
    /// `rawItemCount`, not the compacted valid-track count.
    func savedTracksPage(limit: Int = 50, offset: Int = 0) async throws -> QueuedTrackPage {
        var c = URLComponents(string: "https://api.spotify.com/v1/me/tracks")!
        c.queryItems = [.init(name: "limit", value: String(limit)), .init(name: "offset", value: String(offset))]
        let data = try await authedGET(c.url!)
        let items = try decode(WrappedResp.self, from: data).items ?? []
        return QueuedTrackPage(
            tracks: items.compactMap { $0.resolved?.queued },
            rawItemCount: items.count)
    }

    func savedTracks(limit: Int = 50, offset: Int = 0) async throws -> [QueuedTrack] {
        try await savedTracksPage(limit: limit, offset: offset).tracks
    }

    /// The last (up to 50) recently played tracks — the API's hard limit.
    func recentlyPlayed(limit: Int = 50) async throws -> [QueuedTrack] {
        var c = URLComponents(string: "https://api.spotify.com/v1/me/player/recently-played")!
        c.queryItems = [.init(name: "limit", value: String(limit))]
        let data = try await authedGET(c.url!)
        return (try decode(WrappedResp.self, from: data).items ?? []).compactMap { $0.resolved?.queued }
    }

    struct PlaylistRef { let id: String; let name: String; let ownerId: String }

    struct PlaylistPage {
        let playlists: [PlaylistRef]
        let rawItemCount: Int
    }

    private struct MeResp: Decodable { var id: String }
    func currentUserId() async throws -> String {
        try decode(MeResp.self, from: try await authedGET(URL(string: "https://api.spotify.com/v1/me")!)).id
    }

    /// One raw page of playlists in the user's library (owned + followed).
    func playlistsPage(limit: Int = 50, offset: Int = 0) async throws -> PlaylistPage {
        struct Resp: Decodable {
            struct PL: Decodable {
                struct Owner: Decodable { var id: String? }
                var id: String?
                var name: String?
                var owner: Owner?
            }
            var items: [PL]?
        }
        let pageSize = min(50, max(1, limit))
        var components = URLComponents(string: "https://api.spotify.com/v1/me/playlists")!
        components.queryItems = [.init(name: "limit", value: String(pageSize)),
                                 .init(name: "offset", value: String(max(0, offset)))]
        let raw = try decode(Resp.self,
                             from: try await authedGET(components.url!)).items ?? []
        let playlists = raw.compactMap { item -> PlaylistRef? in
            guard let id = item.id else { return nil }
            return PlaylistRef(id: id, name: item.name ?? "",
                               ownerId: item.owner?.id ?? "")
        }
        return PlaylistPage(playlists: playlists, rawItemCount: raw.count)
    }

    /// Bounded compatibility helper. Library imports use a persisted page
    /// cursor instead of restarting this aggregation at offset zero.
    func playlists(limit: Int = 2_000,
                   shouldContinue: @escaping () -> Bool = { true }) async throws -> [PlaylistRef] {
        var out: [PlaylistRef] = []
        var offset = 0
        let boundedLimit = max(0, limit)
        while offset < boundedLimit {
            try Task.checkCancellation()
            guard shouldContinue() else { return out }
            let pageSize = min(50, boundedLimit - offset)
            let page = try await playlistsPage(limit: pageSize, offset: offset)
            if page.rawItemCount == 0 { break }
            out.append(contentsOf: page.playlists)
            offset += page.rawItemCount
            if page.rawItemCount < pageSize { break }
        }
        return out
    }

    /// Compatibility convenience for callers that do not need a resumable raw
    /// cursor. Library imports use `playlistTracksScan` directly.
    func playlistTracks(_ id: String, limit: Int = 5_000,
                        shouldContinue: @escaping () -> Bool = { true }) async throws -> [QueuedTrack] {
        try await playlistTracksScan(id, startOffset: 0, rawItemLimit: limit,
                                     shouldContinue: shouldContinue).tracks
    }

    /// Scans at most `rawItemLimit` playlist rows, including unavailable/local
    /// items. This makes the request bound independent of how many rows can be
    /// converted into lyric queries.
    func playlistTracksScan(_ id: String, startOffset: Int = 0,
                            rawItemLimit: Int,
                            shouldContinue: @escaping () -> Bool = { true }) async throws -> TrackScan {
        var out: [QueuedTrack] = []
        let maximumOffset = 100_000
        var offset = min(max(0, startOffset), maximumOffset)
        var rawItemCount = 0
        var reachedEnd = false
        let boundedLimit = max(0, rawItemLimit)
        while offset < maximumOffset, rawItemCount < boundedLimit {
            try Task.checkCancellation()
            guard shouldContinue() else {
                return TrackScan(tracks: out, rawItemCount: rawItemCount,
                                 nextOffset: offset, reachedEnd: false)
            }
            let pageSize = min(50, boundedLimit - rawItemCount)
            var c = URLComponents(string: "https://api.spotify.com/v1/playlists/\(id)/items")!
            c.queryItems = [
                .init(name: "limit", value: String(pageSize)),
                .init(name: "offset", value: String(offset)),
                .init(name: "fields", value: "items(item(id,name,artists(name),album(name),duration_ms))"),
            ]
            let page = try decode(WrappedResp.self, from: try await authedGET(c.url!)).items ?? []
            if page.isEmpty {
                reachedEnd = true
                break
            }
            rawItemCount += page.count
            out.append(contentsOf: page.compactMap { $0.resolved?.queued })
            offset += page.count
            if page.count < pageSize {
                reachedEnd = true
                break
            }
        }
        if offset >= maximumOffset { reachedEnd = true }
        return TrackScan(tracks: out, rawItemCount: rawItemCount,
                         nextOffset: offset, reachedEnd: reachedEnd)
    }

    /// Compatibility convenience for a scan beginning at the first album.
    func savedAlbumsTracks(limit: Int = 5_000,
                           shouldContinue: @escaping () -> Bool = { true }) async throws -> [QueuedTrack] {
        try await savedAlbumsTracksScan(startAlbumOffset: 0, startTrackOffset: 0,
                                        rawTrackLimit: limit, albumItemLimit: 50,
                                        shouldContinue: shouldContinue).tracks
    }

    /// Scans saved albums with a two-dimensional continuation. Long albums are
    /// paginated before advancing the album cursor, so a raw-track budget can
    /// never silently skip the remainder of an album or fetched album page.
    func savedAlbumsTracksScan(startAlbumOffset: Int = 0,
                               startTrackOffset: Int = 0,
                               rawTrackLimit: Int,
                               albumItemLimit: Int,
                               shouldContinue: @escaping () -> Bool = { true }) async throws -> SavedAlbumScan {
        struct Resp: Decodable {
            struct Item: Decodable {
                struct Album: Decodable {
                    struct Tracks: Decodable {
                        var items: [APITrack]?
                        var total: Int?
                    }
                    var id: String?
                    var name: String?
                    var tracks: Tracks?
                }
                var album: Album?
            }
            var items: [Item]?
        }
        var out: [QueuedTrack] = []
        var albumOffset = max(0, startAlbumOffset)
        var trackOffset = max(0, startTrackOffset)
        var rawTrackCount = 0
        var albumItemCount = 0
        var reachedEnd = false
        let boundedTrackLimit = max(0, rawTrackLimit)
        let boundedAlbumLimit = max(0, albumItemLimit)

        while rawTrackCount < boundedTrackLimit,
              albumItemCount < boundedAlbumLimit {
            try Task.checkCancellation()
            guard shouldContinue() else {
                return SavedAlbumScan(
                    tracks: out, rawTrackCount: rawTrackCount,
                    nextAlbumOffset: albumOffset, nextTrackOffset: trackOffset,
                    reachedEnd: false)
            }

            var components = URLComponents(string: "https://api.spotify.com/v1/me/albums")!
            components.queryItems = [.init(name: "limit", value: "1"),
                                     .init(name: "offset", value: String(albumOffset))]
            let page = try decode(
                Resp.self, from: try await authedGET(components.url!)).items ?? []
            guard let item = page.first else {
                reachedEnd = true
                break
            }

            albumItemCount += 1
            guard let album = item.album else {
                albumOffset += 1
                trackOffset = 0
                continue
            }
            let initialTracks = album.tracks?.items ?? []
            let totalTracks = max(initialTracks.count,
                                  max(0, album.tracks?.total ?? initialTracks.count))
            var albumTrackOffset = min(trackOffset, totalTracks)

            while albumTrackOffset < totalTracks,
                  rawTrackCount < boundedTrackLimit {
                try Task.checkCancellation()
                guard shouldContinue() else {
                    return SavedAlbumScan(
                        tracks: out, rawTrackCount: rawTrackCount,
                        nextAlbumOffset: albumOffset,
                        nextTrackOffset: albumTrackOffset,
                        reachedEnd: false)
                }
                let remaining = boundedTrackLimit - rawTrackCount
                let rawTracks: [APITrack]
                let requested: Int
                if albumTrackOffset < initialTracks.count {
                    requested = min(remaining,
                                    initialTracks.count - albumTrackOffset)
                    rawTracks = Array(initialTracks[
                        albumTrackOffset..<(albumTrackOffset + requested)])
                } else if let albumID = album.id {
                    requested = min(50, remaining)
                    var trackComponents = URLComponents(
                        string: "https://api.spotify.com/v1/albums/\(albumID)/tracks")!
                    trackComponents.queryItems = [
                        .init(name: "limit", value: String(requested)),
                        .init(name: "offset", value: String(albumTrackOffset)),
                    ]
                    rawTracks = try decode(
                        ItemsResp.self,
                        from: try await authedGET(trackComponents.url!)).items ?? []
                } else {
                    // No stable ID means the embedded portion is all that can
                    // be retrieved; do not loop forever on malformed metadata.
                    albumTrackOffset = totalTracks
                    break
                }

                guard !rawTracks.isEmpty else {
                    albumTrackOffset = totalTracks
                    break
                }
                rawTrackCount += rawTracks.count
                albumTrackOffset += rawTracks.count
                for track in rawTracks {
                    guard let id = track.id, let name = track.name,
                          let artists = track.artists, !artists.isEmpty else { continue }
                    out.append(QueuedTrack(
                        id: id,
                        query: TrackQuery(
                            title: name,
                            artist: artists.map(\.name).joined(separator: ", "),
                            album: album.name ?? "",
                            durationSec: (track.duration_ms ?? 0) / 1000)))
                }
                if rawTracks.count < requested {
                    albumTrackOffset = totalTracks
                }
            }

            if albumTrackOffset < totalTracks {
                trackOffset = albumTrackOffset
                break
            }
            albumOffset += 1
            trackOffset = 0
        }

        return SavedAlbumScan(
            tracks: out, rawTrackCount: rawTrackCount,
            nextAlbumOffset: albumOffset, nextTrackOffset: trackOffset,
            reachedEnd: reachedEnd)
    }

    // MARK: Transport (Premium-only, like all Web API playback control)

    /// Compatibility wrappers for background/menu actions that intentionally
    /// do not present an error. Interactive UI should use the reporting forms.
    func play() async { try? await playReportingErrors() }
    func pause() async { try? await pauseReportingErrors() }
    func next() async { try? await nextReportingErrors() }
    func previous() async { try? await previousReportingErrors() }

    func playReportingErrors() async throws { try await playerCommand("play", method: "PUT") }
    func pauseReportingErrors() async throws { try await playerCommand("pause", method: "PUT") }
    func nextReportingErrors() async throws { try await playerCommand("next", method: "POST") }
    func previousReportingErrors() async throws { try await playerCommand("previous", method: "POST") }

    private func playerCommand(_ path: String, method: String) async throws {
        try await Self.withDeviceFallback(
            last: await lastDevice.value, devices: devicesReportingErrors
        ) { deviceID in
            var components = URLComponents(string: "https://api.spotify.com/v1/me/player/\(path)")!
            if let deviceID {
                components.queryItems = (components.queryItems ?? []) + [.init(name: "device_id", value: deviceID)]
            }
            var req = URLRequest(url: components.url!)
            req.httpMethod = method
            req.setValue("0", forHTTPHeaderField: "Content-Length")
            req.timeoutInterval = 10
            _ = try await self.perform(req)
        }
    }

    /// Sends a command to the active device. If Spotify no longer knows which one
    /// that is, sends it once more to the device the music was playing on. Spotify
    /// rejected the first attempt, so nothing can happen twice.
    static func withDeviceFallback(last: PlaybackDevice?, devices: () async throws -> [Device],
                                   send: (_ deviceID: String?) async throws -> Void) async throws {
        do {
            try await send(nil)
        } catch let error as SpotifyError where error.meansNoActiveDevice {
            guard let device = device(for: last, in: try await devices()) else {
                throw SpotifyError.noActiveDevice
            }
            AppLog.playback.notice("No active device; repeating the command for a known one")
            try await send(device.id)
        }
    }

    /// The device that is meant when Spotify does not know. Never a guess between
    /// several, so music cannot start in the wrong room.
    static func device(for last: PlaybackDevice?, in devices: [Device]) -> Device? {
        if let active = devices.first(where: \.isActive) { return active }
        if let last {
            if let same = devices.first(where: { $0.id == last.id }) { return same }
            // Ids change when Spotify restarts; names do not.
            let namesakes = devices.filter { $0.name == last.name && $0.type == last.type }
            return namesakes.count == 1 ? namesakes[0] : nil
        }
        return devices.count == 1 ? devices[0] : nil
    }

    /// Makes Spotify notice its own player again. Keeps music playing or paused.
    func reviveSession() async throws {
        let devices = try await devicesReportingErrors()
        guard !devices.contains(where: \.isActive),
              let device = Self.device(for: await lastDevice.value, in: devices) else { return }
        AppLog.playback.notice("Reactivating the last device")
        try await transferPlaybackReportingErrors(to: device.id)
    }

    func setShuffle(_ enabled: Bool) async throws {
        try await playerCommand("shuffle?state=\(enabled)", method: "PUT")
    }

    func setRepeat(_ mode: RepeatMode) async throws {
        try await playerCommand("repeat?state=\(mode.rawValue)", method: "PUT")
    }

    func setVolume(_ percent: Int) async throws {
        try await playerCommand("volume?volume_percent=\(min(100, max(0, percent)))", method: "PUT")
    }

    // MARK: Liked Songs

    private func libraryURL(_ path: String, trackId: String) -> URL {
        var components = URLComponents(string: "https://api.spotify.com/v1/me/library\(path)")!
        components.queryItems = [.init(name: "uris", value: "spotify:track:\(trackId)")]
        return components.url!
    }

    func isLiked(_ trackId: String) async throws -> Bool {
        let data = try await authedGET(libraryURL("/contains", trackId: trackId))
        return try decode([Bool].self, from: data).first ?? false
    }

    func setLiked(_ liked: Bool, trackId: String) async throws {
        var req = URLRequest(url: libraryURL("", trackId: trackId))
        req.httpMethod = liked ? "PUT" : "DELETE"
        req.setValue("0", forHTTPHeaderField: "Content-Length")
        req.timeoutInterval = 10
        _ = try await perform(req)
    }

    // MARK: Devices (Spotify Connect)

    /// A Spotify Connect playback device.
    struct Device: Identifiable {
        let id: String
        let name: String
        let type: String        // "Computer", "Smartphone", "Speaker", …
        let isActive: Bool
        let volumePercent: Int?

        /// An SF Symbol that roughly matches the device type.
        var symbolName: String { Self.symbolName(for: type) }

        static func symbolName(for type: String) -> String {
            switch type.lowercased() {
            case "computer":            return "laptopcomputer"
            case "smartphone":          return "iphone"
            case "speaker":             return "hifispeaker.fill"
            case "tv", "avr", "stb":    return "tv"
            case "tablet":              return "ipad"
            case "gameconsole":         return "gamecontroller.fill"
            case "automobile":          return "car.fill"
            case "castaudio", "castvideo": return "wifi"
            default:                    return "music.note"
            }
        }
    }

    private struct DevicesResp: Decodable {
        struct Dev: Decodable {
            var id: String?
            var name: String?
            var type: String?
            var is_active: Bool?
            var volume_percent: Int?
        }
        var devices: [Dev]?
    }

    /// Lists the user's available Spotify Connect devices.
    func devices() async -> [Device] {
        (try? await devicesReportingErrors()) ?? []
    }

    func devicesReportingErrors() async throws -> [Device] {
        let data = try await authedGET(URL(string: "https://api.spotify.com/v1/me/player/devices")!)
        let resp = try decode(DevicesResp.self, from: data)
        return (resp.devices ?? []).compactMap { d in
            guard let id = d.id, let name = d.name else { return nil }
            return Device(id: id, name: name, type: d.type ?? "",
                          isActive: d.is_active ?? false, volumePercent: d.volume_percent)
        }
    }

    /// Moves playback to another device (Spotify Connect transfer). Keeps the
    /// current play/pause state.
    func transferPlayback(to deviceId: String) async {
        try? await transferPlaybackReportingErrors(to: deviceId)
    }

    func transferPlaybackReportingErrors(to deviceId: String) async throws {
        var req = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player")!)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Omitting `play` asks Spotify to retain the current playback state.
        // Supplying `true` would unexpectedly start a paused session.
        req.httpBody = try JSONSerialization.data(withJSONObject: ["device_ids": [deviceId]])
        req.timeoutInterval = 10
        _ = try await perform(req)
    }

    /// Seeks playback to a position (used by click-to-seek in the popover).
    func seek(toMs ms: Int) async throws {
        try await playerCommand("seek?position_ms=\(max(0, ms))", method: "PUT")
    }
}

/// "20 seconds", "5 minutes", "3 hours"
func waitDescription(_ seconds: TimeInterval) -> String {
    let seconds = max(1, seconds)
    let (count, unit) = seconds < 90 ? (seconds, "second")
        : seconds < 5400 ? (seconds / 60, "minute") : (seconds / 3600, "hour")
    let number = Int(count.rounded(.up))
    return "\(number) \(unit)\(number == 1 ? "" : "s")"
}

func spotifyRetryDelay(_ response: HTTPURLResponse, attempt: Int) -> TimeInterval {
    if let value = response.value(forHTTPHeaderField: "Retry-After"),
       let seconds = TimeInterval(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
        // Asking again too early can prolong the block.
        return min(86_400, max(0.25, seconds))
    }
    return min(30, pow(2, Double(attempt + 1)))
}

private func spotifyTransient(_ error: Error) -> Bool {
    guard let urlError = error as? URLError else { return false }
    return [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
            .dnsLookupFailed, .notConnectedToInternet].contains(urlError.code)
}

private func classifySpotifyError(status: Int, data: Data) -> SpotifyError {
    struct Envelope: Decodable {
        struct Detail: Decodable {
            var message: String?
            var reason: String?
        }
        var error: Detail?
        var reason: String?
    }
    let envelope = try? JSONDecoder().decode(Envelope.self, from: data)
    let message = envelope?.error?.message
        ?? String(data: data.prefix(512), encoding: .utf8)
        ?? ""
    let reason = (envelope?.reason ?? envelope?.error?.reason)?.uppercased() ?? ""
    let combined = (reason + " " + message).uppercased()
    switch status {
    case 401:
        return .unauthorized
    case 403 where combined.contains("PREMIUM"):
        return .premiumRequired
    case 403:
        return .forbidden(message)
    case 429 where combined.contains("QUOTA_EXCEEDED"):
        return .quotaExceeded
    case 404 where combined.contains("DEVICE"):
        return .noActiveDevice
    default:
        return .http(status, message.replacingOccurrences(of: "\n", with: " "))
    }
}
