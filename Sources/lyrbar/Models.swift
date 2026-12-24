import Foundation
import CryptoKit

enum RepeatMode: String, Equatable, Sendable {
    case off
    case context
    case track

    /// The order Spotify's own clients step through.
    var next: RepeatMode {
        switch self {
        case .off: return .context
        case .context: return .track
        case .track: return .off
        }
    }
}

/// The Spotify Connect device a playback snapshot came from.
struct PlaybackDevice: Equatable, Sendable {
    var id: String?
    var name: String
    var type: String
    var volumePercent: Int?
    var supportsVolume: Bool
}

/// A snapshot of Spotify playback at a point in time.
struct NowPlaying: Equatable {
    var trackId: String
    var title: String
    var artist: String
    var album: String
    var durationMs: Int
    var progressMs: Int
    var isPlaying: Bool
    /// Album artwork URL (for the popover header); nil when unavailable.
    var artworkURL: String?
    /// Monotonic timestamp captured when this snapshot was fetched, used to
    /// extrapolate the current position between polls.
    var capturedAt: TimeInterval
    var shuffle = false
    var repeatMode: RepeatMode = .off
    var device: PlaybackDevice?

    /// True playback position extrapolated to `now`, without any lyric offset.
    func position(at now: TimeInterval) -> Int {
        guard isPlaying else { return progressMs }
        return progressMs + Int((now - capturedAt) * 1000)
    }

    var query: TrackQuery {
        TrackQuery(title: title, artist: artist, album: album, durationSec: durationMs / 1000)
    }
}

struct TrackQuery {
    var title: String
    var artist: String
    var album: String
    var durationSec: Int
}

struct LyricLine: Codable {
    var timeMs: Int
    var text: String
}

/// Provider-supplied identity used to explain and consistently rank a lyric
/// candidate. Every field is optional so rows cached by older releases remain
/// decodable.
struct LyricsMatchMetadata: Codable, Equatable {
    var title: String?
    var artist: String?
    var album: String?
    var durationSec: Int?
    var providerId: String?
    var exactMatch: Bool

    init(title: String? = nil, artist: String? = nil, album: String? = nil,
         durationSec: Int? = nil, providerId: String? = nil,
         exactMatch: Bool = false) {
        self.title = title
        self.artist = artist
        self.album = album
        self.durationSec = durationSec
        self.providerId = providerId
        self.exactMatch = exactMatch
    }
}

/// One candidate set of lyrics from some provider. `lines` empty == plain only.
struct LyricsResult: Codable {
    var lines: [LyricLine]
    var plain: String?
    var source: String      // "LRCLIB" / "NetEase"
    var label: String       // human-friendly description for the candidate menu
    var match: LyricsMatchMetadata? = nil
    /// Query-relative score in the range 0...1. This is populated by
    /// `LyricsService`; it is optional for compatibility with existing caches.
    var matchScore: Double? = nil
    var synced: Bool { !lines.isEmpty }

    /// Stable identity for a candidate, used to remember trashed (wrong) matches.
    var fingerprint: String {
        let fields: [String]
        if let providerID = match?.providerId?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !providerID.isEmpty {
            // Provider identity is more durable than lyrics text, which a
            // provider may correct without intending to create a new match.
            fields = ["lyrbar-candidate-v2", "provider", source, providerID]
        } else {
            // Length-prefixed fields make the representation unambiguous while
            // retaining every byte of lyric content. In particular, changes
            // after the first few lines (or late in a long plain lyric) must
            // produce a different identity.
            var content = ["lyrbar-candidate-v2", "content", source,
                           plain ?? "", String(lines.count)]
            for line in lines {
                content.append(String(line.timeMs))
                content.append(line.text)
            }
            fields = content
        }

        let canonical = fields.map { "\($0.utf8.count):\($0)" }.joined()
        let digest = SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "v2#\(digest)"
    }

    /// Fingerprints emitted by released versions before the stable v2 format.
    /// Keeping these aliases prevents an old “wrong match” choice from being
    /// forgotten merely because the identity scheme was improved.
    var legacyRejectionFingerprints: Set<String> {
        if lines.isEmpty {
            return ["\(source)#0#"]
        }
        let head = lines.prefix(3).map(\.text).joined(separator: "|")
        return ["\(source)#\(lines.count)#\(head.prefix(80))"]
    }

    /// Every identity that should suppress this candidate in rejection history.
    var rejectionFingerprints: Set<String> {
        legacyRejectionFingerprints.union([fingerprint])
    }

    func isRejected(by rejectedFingerprints: Set<String>) -> Bool {
        !rejectionFingerprints.isDisjoint(with: rejectedFingerprints)
    }
}
