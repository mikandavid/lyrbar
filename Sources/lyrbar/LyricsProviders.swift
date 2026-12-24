import Foundation

enum LyricsProviderError: LocalizedError {
    case invalidResponse(provider: String)
    case network(provider: String, message: String)
    case httpStatus(provider: String, status: Int, message: String)
    case rateLimited(provider: String, retryAfter: TimeInterval)
    case decoding(provider: String, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse(let provider):
            return "\(provider) returned an invalid response."
        case .network(let provider, let message):
            return "Could not reach \(provider): \(message)"
        case .httpStatus(let provider, let status, let message):
            let detail = message.isEmpty ? "" : " \(message)"
            return "\(provider) request failed (HTTP \(status)).\(detail)"
        case .rateLimited(let provider, let retryAfter):
            return "\(provider) is busy. Try again in \(max(1, Int(retryAfter.rounded(.up)))) seconds."
        case .decoding(let provider, let message):
            return "\(provider) returned data Lyrbar could not read: \(message)"
        }
    }
}

protocol LyricsProvider {
    var name: String { get }
    /// Error-reporting API for interactive UI and import diagnostics.
    func fetchCandidatesReportingErrors(_ q: TrackQuery) async throws -> [LyricsResult]
}

extension LyricsProvider {
    /// Compatibility path for best-effort prefetches. User-initiated work
    /// should call the error-reporting variant instead.
    func fetchCandidates(_ q: TrackQuery) async -> [LyricsResult] {
        (try? await fetchCandidatesReportingErrors(q)) ?? []
    }
}

enum LyricsResolutionStage: Equatable {
    case primary
    case secondary
    case final
}

struct LyricsResolutionUpdate {
    var stage: LyricsResolutionStage
    var candidates: [LyricsResult]
    var error: LyricsProviderError?
    var isFinal: Bool { stage == .final }
}

enum LyricsService {
    /// Fast path: the chosen provider only (LRCLIB for Auto).
    static func primary(for q: TrackQuery, kind: LyricsProviderKind) async -> [LyricsResult] {
        (try? await primaryReportingErrors(for: q, kind: kind)) ?? []
    }

    static func primaryReportingErrors(for q: TrackQuery,
                                       kind: LyricsProviderKind) async throws -> [LyricsResult] {
        let raw: [LyricsResult]
        switch kind {
        case .netease:
            raw = try await NetEaseProvider().fetchCandidatesReportingErrors(q)
        case .lrclib, .auto:
            raw = try await LRCLIBProvider().fetchCandidatesReportingErrors(q)
        }
        return ranked(raw, for: q, filterScriptMismatch: kind == .auto)
    }

    /// Secondary Auto source. Calling this discloses title/artist metadata to
    /// NetEase, so it is deliberately separate from a successful primary
    /// lookup and can be triggered only when fallback/alternatives are needed.
    static func secondary(for q: TrackQuery, kind: LyricsProviderKind) async -> [LyricsResult] {
        (try? await secondaryReportingErrors(for: q, kind: kind)) ?? []
    }

    static func secondaryReportingErrors(for q: TrackQuery,
                                         kind: LyricsProviderKind) async throws -> [LyricsResult] {
        guard kind == .auto else { return [] }
        let raw = try await NetEaseProvider().fetchCandidatesReportingErrors(q)
        return ranked(raw, for: q, filterScriptMismatch: true)
    }

    /// Default full resolution is privacy-conscious: Auto consults NetEase
    /// only when LRCLIB has no usable result. Use `progressive(...,
    /// includeSecondaryAlternatives: true)` after an explicit user request to
    /// enrich an existing result with cross-provider alternatives.
    static func resolve(_ q: TrackQuery, kind: LyricsProviderKind) async -> [LyricsResult] {
        (try? await resolveReportingErrors(q, kind: kind)) ?? []
    }

    static func resolveReportingErrors(_ q: TrackQuery,
                                       kind: LyricsProviderKind,
                                       excludingFingerprints: Set<String> = []) async throws -> [LyricsResult] {
        var primaryFailure: Error?
        do {
            let first = try await primaryReportingErrors(for: q, kind: kind)
                .filter { !$0.isRejected(by: excludingFingerprints) }
            if kind != .auto || !first.isEmpty { return first }
        } catch {
            guard kind == .auto else { throw error }
            primaryFailure = error
            try Task.checkCancellation()
        }
        // These results are saved for later. A fallback found during an outage
        // must not replace what the preferred source would have offered.
        if let primaryFailure { throw primaryFailure }
        return try await secondaryReportingErrors(for: q, kind: kind)
            .filter { !$0.isRejected(by: excludingFingerprints) }
    }

    /// Produces a primary update as soon as it arrives and, when requested,
    /// follows it with deterministically merged secondary alternatives. In
    /// Auto mode an empty/failed primary lookup always falls back to NetEase.
    static func progressive(_ q: TrackQuery, kind: LyricsProviderKind,
                            includeSecondaryAlternatives: Bool = false,
                            excludingFingerprints: Set<String> = [])
        -> AsyncStream<LyricsResolutionUpdate> {
        AsyncStream { continuation in
            let task = Task {
                func mappedError(_ error: Error, provider: String) -> LyricsProviderError {
                    if let error = error as? LyricsProviderError { return error }
                    return .network(provider: provider, message: error.localizedDescription)
                }

                // NetEase has no separate exact endpoint, so its first complete
                // response is also the final response.
                if kind == .netease {
                    do {
                        let results = try await primaryReportingErrors(for: q, kind: kind)
                            .filter { !$0.isRejected(by: excludingFingerprints) }
                        continuation.yield(LyricsResolutionUpdate(
                            stage: .final, candidates: results, error: nil))
                    } catch is CancellationError {
                        continuation.finish()
                        return
                    } catch {
                        continuation.yield(LyricsResolutionUpdate(
                            stage: .final, candidates: [],
                            error: mappedError(error, provider: "NetEase")))
                    }
                    continuation.finish()
                    return
                }

                var first: [LyricsResult] = []
                var primaryError: LyricsProviderError?
                var lastPrimaryFingerprints: [String]?
                let lrclib = LRCLIBProvider()

                // `/api/get` is a fast exact lookup. Publish it immediately;
                // fuzzy search is enrichment and must never hold a usable hit
                // behind its retry/backoff window.
                do {
                    if let exact = try await lrclib.fetchExactCandidateReportingErrors(q) {
                        first = ranked([exact], for: q,
                                       filterScriptMismatch: kind == .auto)
                            .filter { !$0.isRejected(by: excludingFingerprints) }
                        if !first.isEmpty {
                            continuation.yield(LyricsResolutionUpdate(
                                stage: .primary, candidates: first, error: nil))
                            lastPrimaryFingerprints = first.map(\.fingerprint)
                        }
                    }
                } catch is CancellationError {
                    continuation.finish()
                    return
                } catch {
                    primaryError = mappedError(error, provider: "LRCLIB")
                }

                do {
                    let search = try await lrclib.fetchSearchCandidatesReportingErrors(q)
                    first = merge(first, search, for: q,
                                  filterScriptMismatch: kind == .auto)
                        .filter { !$0.isRejected(by: excludingFingerprints) }
                    if !first.isEmpty { primaryError = nil }
                } catch is CancellationError {
                    continuation.finish()
                    return
                } catch {
                    // An exact result is already complete and usable; only an
                    // otherwise-empty LRCLIB lookup carries the search failure.
                    if first.isEmpty {
                        primaryError = mappedError(error, provider: "LRCLIB")
                    }
                }

                let needsSecondary = kind == .auto
                    && (first.isEmpty || includeSecondaryAlternatives)
                if !needsSecondary {
                    continuation.yield(LyricsResolutionUpdate(
                        stage: .final, candidates: first, error: primaryError))
                    continuation.finish()
                    return
                }

                // Let the live UI render LRCLIB before a slower enrichment.
                if lastPrimaryFingerprints != first.map(\.fingerprint) || first.isEmpty {
                    continuation.yield(LyricsResolutionUpdate(
                        stage: .primary, candidates: first, error: primaryError))
                }
                do {
                    let second = try await secondaryReportingErrors(for: q, kind: kind)
                        .filter { !$0.isRejected(by: excludingFingerprints) }
                    let merged = merge(first, second, for: q,
                                       filterScriptMismatch: true)
                    continuation.yield(LyricsResolutionUpdate(
                        stage: .final, candidates: merged, error: primaryError))
                } catch is CancellationError {
                    // A rendered primary result remains valid if enrichment is cancelled.
                } catch let error as LyricsProviderError {
                    continuation.yield(LyricsResolutionUpdate(
                        stage: .final, candidates: first, error: error))
                } catch {
                    continuation.yield(LyricsResolutionUpdate(
                        stage: .final, candidates: first,
                        error: .network(provider: "NetEase", message: error.localizedDescription)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func merge(_ lhs: [LyricsResult], _ rhs: [LyricsResult],
                      for q: TrackQuery, filterScriptMismatch: Bool) -> [LyricsResult] {
        ranked(dedup(lhs + rhs), for: q,
               filterScriptMismatch: filterScriptMismatch)
    }

    /// One scoring function for every source prevents provider completion order
    /// from influencing which candidate wins.
    private static func ranked(_ input: [LyricsResult], for q: TrackQuery,
                               filterScriptMismatch: Bool) -> [LyricsResult] {
        let filtered = filterScriptMismatch
            ? input.filter { !isScriptMismatch($0, query: q) }
            : input
        return dedup(filtered).map { candidate -> LyricsResult in
            var candidate = candidate
            candidate.matchScore = matchScore(candidate, query: q)
            return candidate
        }.sorted { left, right in
            let ls = left.matchScore ?? 0
            let rs = right.matchScore ?? 0
            if abs(ls - rs) > 0.000_001 { return ls > rs }
            if left.synced != right.synced { return left.synced }
            let le = left.match?.exactMatch ?? false
            let re = right.match?.exactMatch ?? false
            if le != re { return le }
            let lp = left.source == "LRCLIB" ? 0 : 1
            let rp = right.source == "LRCLIB" ? 0 : 1
            if lp != rp { return lp < rp }
            if left.label != right.label { return left.label < right.label }
            return left.fingerprint < right.fingerprint
        }
    }

    private static func matchScore(_ candidate: LyricsResult, query: TrackQuery) -> Double {
        guard let match = candidate.match else {
            return candidate.synced ? 0.54 : 0.5
        }
        let title = match.title.map { levenshteinRatio(normalizedTitle($0), normalizedTitle(query.title)) } ?? 0.5
        let artist = match.artist.map { artistMatch($0, query.artist) } ?? 0.5
        let album = match.album.flatMap { $0.isEmpty ? nil : $0 }
            .map { levenshteinRatio($0, query.album) } ?? 0.5
        let duration: Double
        if let seconds = match.durationSec, seconds > 0, query.durationSec > 0 {
            duration = max(0, 1 - Double(abs(seconds - query.durationSec)) / 30)
        } else {
            duration = 0.5
        }
        let bonuses = (candidate.synced ? 0.04 : 0)
            + (match.exactMatch ? 0.04 : 0)
        return min(1, max(0, 0.46 * title + 0.34 * artist
                          + 0.08 * album + 0.12 * duration + bonuses))
    }
}

// MARK: - HTTP

private actor ProviderRateGate {
    static let shared = ProviderRateGate()
    private var nextAllowed: [String: Date] = [:]

    func wait(for host: String) async throws {
        guard let date = nextAllowed[host] else { return }
        let delay = date.timeIntervalSinceNow
        if delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    func deferRequests(to host: String, by delay: TimeInterval) {
        let proposed = Date().addingTimeInterval(delay)
        if proposed > (nextAllowed[host] ?? .distantPast) {
            nextAllowed[host] = proposed
        }
    }
}

private func http(_ url: URL, provider: String,
                  headers: [String: String] = [:], maxRetries: Int = 2) async throws -> Data {
    let host = url.host ?? provider
    var attempt = 0
    while true {
        try Task.checkCancellation()
        try await ProviderRateGate.shared.wait(for: host)
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("Lyrbar/0.2 (+https://github.com/mikandavid/lyrbar)",
                         forHTTPHeaderField: "User-Agent")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await AppNetwork.session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if attempt < maxRetries, isTransient(error) {
                try await backoff(attempt: attempt)
                attempt += 1
                continue
            }
            throw LyricsProviderError.network(provider: provider, message: error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw LyricsProviderError.invalidResponse(provider: provider)
        }
        if (200...299).contains(http.statusCode) { return data }

        if http.statusCode == 429 {
            let delay = retryDelay(from: http) ?? min(30, pow(2, Double(attempt + 1)))
            await ProviderRateGate.shared.deferRequests(to: host, by: delay)
            if attempt < maxRetries {
                try await backoff(seconds: delay)
                attempt += 1
                continue
            }
            throw LyricsProviderError.rateLimited(provider: provider, retryAfter: delay)
        }
        if (500...599).contains(http.statusCode), attempt < maxRetries {
            try await backoff(attempt: attempt)
            attempt += 1
            continue
        }
        throw LyricsProviderError.httpStatus(
            provider: provider, status: http.statusCode,
            message: responseMessage(data))
    }
}

private func backoff(attempt: Int) async throws {
    try await backoff(seconds: min(4, 0.5 * pow(2, Double(attempt))))
}

private func backoff(seconds: TimeInterval) async throws {
    try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
}

private func retryDelay(from response: HTTPURLResponse) -> TimeInterval? {
    guard let value = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
    if let seconds = TimeInterval(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
        return min(60, max(0.25, seconds))
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
    return formatter.date(from: value).map { min(60, max(0.25, $0.timeIntervalSinceNow)) }
}

private func responseMessage(_ data: Data) -> String {
    guard !data.isEmpty else { return "" }
    let text = String(data: data.prefix(512), encoding: .utf8) ?? ""
    return text.replacingOccurrences(of: "\n", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

private func isTransient(_ error: Error) -> Bool {
    guard let urlError = error as? URLError else { return false }
    return [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
            .dnsLookupFailed, .notConnectedToInternet].contains(urlError.code)
}

// MARK: - Matching helpers

private func normalizedTitle(_ value: String) -> String {
    value.lowercased()
        .replacingOccurrences(of: #"\s*[\(\[].*?(feat\.?|ft\.?|version|remaster|live).*?[\)\]]"#,
                              with: "", options: .regularExpression)
        .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

private func levenshteinRatio(_ a: String, _ b: String) -> Double {
    let s = a.lowercased(), t = b.lowercased()
    if s == t { return 1 }
    if s.isEmpty || t.isEmpty { return 0 }
    let sc = Array(s), tc = Array(t)
    var previous = Array(0...tc.count)
    var current = [Int](repeating: 0, count: tc.count + 1)
    for i in 1...sc.count {
        current[0] = i
        for j in 1...tc.count {
            let cost = sc[i - 1] == tc[j - 1] ? 0 : 1
            current[j] = min(previous[j] + 1, current[j - 1] + 1,
                             previous[j - 1] + cost)
        }
        swap(&previous, &current)
    }
    return 1 - Double(previous[tc.count]) / Double(max(sc.count, tc.count))
}

/// Artist-name similarity that tolerates features, "&", and ordering.
func artistMatch(_ a: String, _ b: String) -> Double {
    let x = canonicalArtist(a)
    let y = canonicalArtist(b)
    guard !x.isEmpty, !y.isEmpty else { return 0 }
    if x == y { return 1 }

    let xa = artistComponents(a)
    let ya = artistComponents(b)
    guard !xa.isEmpty, !ya.isEmpty else { return 0 }

    let xs = Set(xa)
    let ys = Set(ya)
    if xs == ys { return 1 }

    // A provider often includes featured performers while Spotify credits only
    // the primary artist (or vice versa). Exact subset matches remain strong,
    // without treating arbitrary string prefixes as artist matches.
    if xs.isSubset(of: ys) || ys.isSubset(of: xs) {
        return 0.92
    }

    // Greedily pair the closest unique components. This makes collaborator
    // ordering irrelevant while penalising unmatched names.
    var pairs: [(score: Double, x: Int, y: Int)] = []
    for (xi, lhs) in xa.enumerated() {
        for (yi, rhs) in ya.enumerated() {
            pairs.append((levenshteinRatio(lhs, rhs), xi, yi))
        }
    }
    pairs.sort {
        if abs($0.score - $1.score) > 0.000_001 { return $0.score > $1.score }
        if $0.x != $1.x { return $0.x < $1.x }
        return $0.y < $1.y
    }

    var usedX = Set<Int>()
    var usedY = Set<Int>()
    var componentScore = 0.0
    for pair in pairs where !usedX.contains(pair.x) && !usedY.contains(pair.y) {
        usedX.insert(pair.x)
        usedY.insert(pair.y)
        componentScore += pair.score
    }
    componentScore /= Double(max(xa.count, ya.count))

    // Levenshtein similarity is safe here because it does not award substring
    // containment. For example, “Queen” no longer strongly matches “Queens of
    // the Stone Age”.
    return max(levenshteinRatio(x, y), componentScore)
}

private func canonicalArtist(_ value: String) -> String {
    let folded = value
        .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                 locale: Locale(identifier: "en_US_POSIX"))
    let scalars = folded.unicodeScalars.map { scalar -> Character in
        if CharacterSet.alphanumerics.contains(scalar) {
            return Character(String(scalar))
        }
        return " "
    }
    return String(scalars).split(whereSeparator: \.isWhitespace)
        .joined(separator: " ")
}

private func artistComponents(_ value: String) -> [String] {
    let connectorPattern = #"(?i)\s*(?:,|&|\+|;|\b(?:feat(?:uring)?|ft|with|and)\b\.?)\s*"#
    let separated = value.replacingOccurrences(
        of: connectorPattern, with: "|", options: .regularExpression)
    var seen = Set<String>()
    return separated.split(separator: "|").compactMap { part in
        let component = canonicalArtist(String(part))
        guard !component.isEmpty, seen.insert(component).inserted else { return nil }
        return component
    }
}

private func isCJK(_ scalar: Unicode.Scalar) -> Bool {
    let value = scalar.value
    return (0x3040...0x30FF).contains(value)
        || (0x3400...0x9FFF).contains(value)
        || (0xF900...0xFAFF).contains(value)
        || (0xAC00...0xD7AF).contains(value)
}

func containsCJK(_ value: String) -> Bool { value.unicodeScalars.contains(where: isCJK) }

private func fractionCJK(_ value: String) -> Double {
    let letters = value.unicodeScalars.filter { CharacterSet.letters.contains($0) }
    guard !letters.isEmpty else { return 0 }
    return Double(letters.filter(isCJK).count) / Double(letters.count)
}

func isScriptMismatch(_ result: LyricsResult, query: TrackQuery) -> Bool {
    if containsCJK(query.title + " " + query.artist) { return false }
    let text = result.lines.isEmpty ? (result.plain ?? "")
        : result.lines.map(\.text).joined(separator: " ")
    return fractionCJK(text) > 0.25
}

// MARK: - LRCLIB

struct LRCLIBProvider: LyricsProvider {
    let name = "LRCLIB"

    private struct Row: Decodable {
        var id: Int?
        var trackName: String?
        var artistName: String?
        var albumName: String?
        var duration: Double?
        var instrumental: Bool?
        var plainLyrics: String?
        var syncedLyrics: String?
    }

    func fetchCandidatesReportingErrors(_ q: TrackQuery) async throws -> [LyricsResult] {
        var results: [LyricsResult] = []
        do {
            if let exact = try await fetchExactCandidateReportingErrors(q) {
                results.append(exact)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Exact lookup is an optimization. Search still has a chance to succeed.
        }

        do {
            results.append(contentsOf: try await fetchSearchCandidatesReportingErrors(q))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Exact lyrics already in hand are a complete, useful response;
            // fuzzy enrichment failing must not discard them.
            if !results.isEmpty { return dedup(results) }
            throw error
        }
        return dedup(results)
    }

    func fetchExactCandidateReportingErrors(_ q: TrackQuery) async throws -> LyricsResult? {
        var exactComponents = URLComponents(string: "https://lrclib.net/api/get")!
        exactComponents.queryItems = [
            .init(name: "artist_name", value: q.artist),
            .init(name: "track_name", value: q.title),
            .init(name: "album_name", value: q.album),
            .init(name: "duration", value: String(q.durationSec)),
        ]
        guard let url = exactComponents.url else {
            throw LyricsProviderError.invalidResponse(provider: name)
        }
        do {
            let data = try await http(url, provider: name)
            let row = try decode(Row.self, data: data, provider: name)
            return makeResult(row, exact: true)
        } catch LyricsProviderError.httpStatus(_, 404, _) {
            // A miss is expected; fuzzy search is the fallback.
            return nil
        }
    }

    func fetchSearchCandidatesReportingErrors(_ q: TrackQuery) async throws -> [LyricsResult] {
        var searchComponents = URLComponents(string: "https://lrclib.net/api/search")!
        searchComponents.queryItems = [
            .init(name: "track_name", value: q.title),
            .init(name: "artist_name", value: q.artist),
        ]
        guard let url = searchComponents.url else {
            throw LyricsProviderError.invalidResponse(provider: name)
        }
        let rows = try decode([Row].self,
                              data: try await http(url, provider: name),
                              provider: name)
        let plausible = rows.compactMap { row -> LyricsResult? in
            let titleScore = levenshteinRatio(normalizedTitle(row.trackName ?? ""),
                                              normalizedTitle(q.title))
            let artistScore = artistMatch(row.artistName ?? "", q.artist)
            guard titleScore >= 0.45, artistScore >= 0.3 else { return nil }
            return makeResult(row, exact: false)
        }
        return dedup(plausible)
    }

    private func makeResult(_ row: Row, exact: Bool) -> LyricsResult? {
        let metadata = LyricsMatchMetadata(
            title: row.trackName, artist: row.artistName, album: row.albumName,
            durationSec: seconds(row.duration),
            providerId: row.id.map(String.init), exactMatch: exact)
        if row.instrumental == true {
            return LyricsResult(lines: [], plain: "♪ (instrumental)", source: name,
                                label: "LRCLIB · instrumental", match: metadata)
        }
        let lines = row.syncedLyrics.map(LRC.parse) ?? []
        guard !lines.isEmpty || row.plainLyrics?.isEmpty == false else { return nil }
        let duration = seconds(row.duration) ?? 0
        let tag = exact ? "exact" : "\(duration / 60):\(String(format: "%02d", duration % 60))"
        let label = "LRCLIB · \(row.albumName ?? "?") · \(tag)\(lines.isEmpty ? " (plain)" : "")"
        return LyricsResult(lines: lines, plain: row.plainLyrics, source: name,
                            label: label, match: metadata)
    }
}

// MARK: - NetEase (secondary source)

struct NetEaseProvider: LyricsProvider {
    let name = "NetEase"

    private struct SearchResp: Decodable {
        struct Result: Decodable {
            struct Song: Decodable {
                struct Artist: Decodable { var name: String? }
                struct Album: Decodable { var name: String? }
                var id: Int
                var name: String?
                var artists: [Artist]?
                var album: Album?
                var duration: Int?

                var artistName: String {
                    artists?.compactMap(\.name).joined(separator: ", ") ?? ""
                }
            }
            var songs: [Song]?
        }
        var result: Result?
    }

    private struct LyricResp: Decodable {
        struct LRCBlock: Decodable { var lyric: String? }
        var lrc: LRCBlock?
    }

    func fetchCandidatesReportingErrors(_ q: TrackQuery) async throws -> [LyricsResult] {
        var components = URLComponents(string: "https://music.163.com/api/search/get")!
        components.queryItems = [
            .init(name: "s", value: "\(q.title) \(q.artist)"),
            .init(name: "type", value: "1"),
            .init(name: "limit", value: "5"),
        ]
        guard let url = components.url else {
            throw LyricsProviderError.invalidResponse(provider: name)
        }
        let response = try decode(
            SearchResp.self,
            data: try await http(url, provider: name,
                                 headers: ["Referer": "https://music.163.com"]),
            provider: name)
        let songs = response.result?.songs ?? []

        // Rank metadata before requesting lyrics, reducing downstream requests
        // and guaranteeing result order is independent of network completion.
        let rankedSongs = songs.compactMap { song -> (Double, SearchResp.Result.Song)? in
            let title = levenshteinRatio(normalizedTitle(song.name ?? ""),
                                         normalizedTitle(q.title))
            let artist = artistMatch(song.artistName, q.artist)
            guard title >= 0.4, artist >= 0.25 else { return nil }
            let duration: Double
            if let milliseconds = song.duration, q.durationSec > 0 {
                duration = max(0, 1 - Double(abs(milliseconds / 1000 - q.durationSec)) / 30)
            } else {
                duration = 0.5
            }
            return (0.5 * title + 0.38 * artist + 0.12 * duration, song)
        }.sorted {
            if abs($0.0 - $1.0) > 0.000_001 { return $0.0 > $1.0 }
            return $0.1.id < $1.1.id
        }.prefix(3)

        let fetched = await withTaskGroup(
            of: (Int, LyricsResult?, LyricsProviderError?).self
        ) { group in
            for (index, item) in rankedSongs.enumerated() {
                group.addTask {
                    do { return (index, try await Self.fetchLyric(for: item.1), nil) }
                    catch let error as LyricsProviderError { return (index, nil, error) }
                    catch {
                        return (index, nil, .network(provider: "NetEase",
                                                     message: error.localizedDescription))
                    }
                }
            }
            var output: [(Int, LyricsResult)] = []
            var failures: [(Int, LyricsProviderError)] = []
            for await (index, result, error) in group {
                if let result { output.append((index, result)) }
                if let error { failures.append((index, error)) }
            }
            return (output.sorted { $0.0 < $1.0 }.map(\.1),
                    failures.sorted { $0.0 < $1.0 }.map(\.1))
        }
        try Task.checkCancellation()
        if fetched.0.isEmpty, rankedSongs.count > 0, let error = fetched.1.first {
            throw error
        }
        return fetched.0
    }

    private static func fetchLyric(for song: SearchResp.Result.Song) async throws -> LyricsResult? {
        var components = URLComponents(string: "https://music.163.com/api/song/lyric")!
        components.queryItems = [
            .init(name: "id", value: String(song.id)),
            .init(name: "lv", value: "1"),
            .init(name: "tv", value: "1"),
        ]
        guard let url = components.url else {
            throw LyricsProviderError.invalidResponse(provider: "NetEase")
        }
        let response = try decode(
            LyricResp.self,
            data: try await http(url, provider: "NetEase",
                                 headers: ["Referer": "https://music.163.com"]),
            provider: "NetEase")
        guard let lrcText = response.lrc?.lyric, !lrcText.isEmpty else { return nil }
        let lines = LRC.parse(lrcText)
        let artist = song.artistName.isEmpty ? "?" : song.artistName
        let album = song.album?.name ?? "?"
        let duration = (song.duration ?? 0) / 1000
        let time = duration > 0 ? " · \(duration / 60):\(String(format: "%02d", duration % 60))" : ""
        let label = "NetEase · \(song.name ?? "?") — \(artist) · \(album)\(time)\(lines.isEmpty ? " (plain)" : "")"
        let metadata = LyricsMatchMetadata(
            title: song.name, artist: song.artistName, album: song.album?.name,
            durationSec: duration > 0 ? duration : nil,
            providerId: String(song.id), exactMatch: false)
        return LyricsResult(lines: lines, plain: lines.isEmpty ? lrcText : nil,
                            source: "NetEase", label: label, match: metadata)
    }
}

private func decode<T: Decodable>(_ type: T.Type, data: Data,
                                  provider: String) throws -> T {
    do { return try JSONDecoder().decode(type, from: data) }
    catch {
        throw LyricsProviderError.decoding(provider: provider,
                                           message: error.localizedDescription)
    }
}

private func dedup(_ results: [LyricsResult]) -> [LyricsResult] {
    var seen = Set<String>()
    var output: [LyricsResult] = []
    for result in results where seen.insert(result.fingerprint).inserted {
        output.append(result)
    }
    return output
}

/// Lyrics databases are filled by their users, so numbers can be anything.
private func seconds(_ duration: Double?) -> Int? {
    duration.flatMap { $0 >= 0 && $0 < 86_400 ? Int($0) : nil }
}
