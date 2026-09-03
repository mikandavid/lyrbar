import Foundation
import OSLog

/// Structured diagnostics. Never interpolate song titles, artists, lyrics, or
/// OAuth tokens into these loggers. Error details remain private by default.
enum AppLog {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.lyrbar.app"

    static let auth = Logger(subsystem: subsystem, category: "auth")
    static let playback = Logger(subsystem: subsystem, category: "playback")
    static let lyrics = Logger(subsystem: subsystem, category: "lyrics")
    static let library = Logger(subsystem: subsystem, category: "library")
    static let storage = Logger(subsystem: subsystem, category: "storage")
}
