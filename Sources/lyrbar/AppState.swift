import Foundation

/// A small, UI-facing description of a recoverable product problem.  Keeping
/// this separate from transport/provider error payloads prevents raw API text
/// (which can contain implementation details) from leaking into the interface.
enum AppIssueCategory: String, Equatable, Sendable {
    case authentication
    case credentialStorage
    case connection
    case rateLimited
    case quotaExceeded
    case premiumRequired
    case noActiveDevice
    case providerUnavailable
    case storage
    case unknown
}

struct UserFacingIssue: Error, Equatable, Sendable {
    var category: AppIssueCategory
    var title: String
    var message: String
    var recoveryTitle: String?
    var isRetryable: Bool

    static func connection(_ error: Error? = nil) -> Self {
        let detail: String
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet:
                detail = "You appear to be offline. Lyrbar will reconnect automatically."
            case .timedOut:
                detail = "Spotify took too long to respond. Lyrbar will try again."
            default:
                detail = "Spotify could not be reached. Lyrbar will try again."
            }
        } else {
            detail = "Spotify could not be reached. Lyrbar will try again."
        }
        return Self(category: .connection,
                    title: "Connection interrupted",
                    message: detail,
                    recoveryTitle: "Retry",
                    isRetryable: true)
    }

    static let authenticationRequired = Self(
        category: .authentication,
        title: "Reconnect Spotify",
        message: "Your Spotify authorization is missing or no longer valid.",
        recoveryTitle: "Reconnect",
        isRetryable: false
    )

    static let lyricsUnavailable = Self(
        category: .providerUnavailable,
        title: "Lyrics service unavailable",
        message: "Lyrbar could not reach a lyrics provider. Cached lyrics remain available.",
        recoveryTitle: "Retry",
        isRetryable: true
    )

    static func from(_ error: Error) -> Self {
        if error is CancellationError {
            return Self(category: .unknown,
                        title: "Action cancelled",
                        message: "Nothing was changed.",
                        recoveryTitle: nil,
                        isRetryable: false)
        }

        if let authError = error as? AuthError {
            if case .tokenStorageFailed(let message) = authError {
                return credentialStorage(message)
            }
            return authenticationRequired
        }
        if let tokenError = error as? TokenStoreError {
            return credentialStorage(tokenError.localizedDescription)
        }
        if let storeError = error as? LyricsStoreError {
            return storage(storeError.localizedDescription)
        }

        if let providerError = error as? LyricsProviderError {
            switch providerError {
            case .rateLimited(let provider, let delay):
                return Self(category: .rateLimited,
                            title: provider + " is busy",
                            message: "Try again in about \(max(1, Int(delay.rounded(.up)))) seconds. Cached lyrics are still available.",
                            recoveryTitle: "Retry",
                            isRetryable: true)
            default:
                return lyricsUnavailable
            }
        }

        if let spotifyError = error as? SpotifyError {
            switch spotifyError {
            case .unauthorized:
                return authenticationRequired
            case .premiumRequired:
                return Self(category: .premiumRequired,
                            title: "Spotify Premium required",
                            message: "Spotify currently requires Premium for this developer app to use the Web API. Lyrbar will resume when Premium access is restored.",
                            recoveryTitle: nil,
                            isRetryable: false)
            case .quotaExceeded:
                return Self(category: .quotaExceeded,
                            title: "Spotify quota reached",
                            message: "This developer account has used its shared Spotify API quota. Lyrbar will resume after Spotify makes requests available again.",
                            recoveryTitle: nil,
                            isRetryable: false)
            case .noActiveDevice:
                return Self(category: .noActiveDevice,
                            title: "No active Spotify device",
                            message: "Open Spotify and start playback on a device, then try again.",
                            recoveryTitle: "Retry",
                            isRetryable: true)
            case .rateLimited(let delay):
                return Self(category: .rateLimited,
                            title: "Spotify is busy",
                            message: "Try again in about \(max(1, Int(delay.rounded(.up)))) seconds.",
                            recoveryTitle: "Retry",
                            isRetryable: true)
            case .forbidden:
                return Self(category: .quotaExceeded,
                            title: "Spotify denied this action",
                            message: "Your Spotify app or account cannot perform this action. Check its access and reconnect if permissions changed.",
                            recoveryTitle: nil,
                            isRetryable: false)
            case .http(let status, _) where status == 401:
                return authenticationRequired
            case .http(let status, _) where status == 403:
                return Self(category: .quotaExceeded,
                            title: "Spotify access unavailable",
                            message: "This Spotify developer app or account is not allowed to perform the action.",
                            recoveryTitle: nil,
                            isRetryable: false)
            case .http(let status, _) where status == 429:
                return Self(category: .rateLimited,
                            title: "Spotify is busy",
                            message: "Spotify is temporarily rate limiting requests.",
                            recoveryTitle: "Retry",
                            isRetryable: true)
            case .network, .invalidResponse, .decoding,
                 .http:
                return connection(error)
            }
        }

        if error is URLError { return connection(error) }
        return Self(category: .unknown,
                    title: "Something went wrong",
                    message: "Lyrbar could not complete that action. Try again in a moment.",
                    recoveryTitle: "Retry",
                    isRetryable: true)
    }

    private static func storage(_ detail: String) -> Self {
        Self(category: .storage,
             title: "Could not update local data",
             message: detail,
             recoveryTitle: nil,
             isRetryable: false)
    }

    private static func credentialStorage(_ detail: String) -> Self {
        Self(category: .credentialStorage,
             title: "Could not access Spotify credentials",
             message: detail,
             recoveryTitle: nil,
             isRetryable: false)
    }
}

enum LyricsEngineState: Equatable, Sendable {
    case stopped
    case connecting
    case idle
    case loadingLyrics(track: String)
    case playing(track: String)
    case paused(track: String)
    case suspended
    case stale(lastUpdated: Date?, issue: UserFacingIssue)
    case failed(UserFacingIssue)

    var isProblem: Bool {
        switch self {
        case .stale, .failed: return true
        default: return false
        }
    }
}
