import Foundation

/// Network transport that keeps API, OAuth, provider, and artwork responses out
/// of the shared on-disk URL cache, cookie jar, and credential store.
enum AppNetwork {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }()

    /// Older source builds used Foundation's shared persistent stores. Remove
    /// their process-scoped remnants when the user requests a complete reset.
    static func clearLegacySharedState() {
        URLCache.shared.removeAllCachedResponses()
        if let cookies = HTTPCookieStorage.shared.cookies {
            let lyrbarDomains = [
                "spotify.com", "spotifycdn.com", "scdn.co", "lrclib.net", "163.com",
            ]
            for cookie in cookies where lyrbarDomains.contains(where: {
                cookie.domain == $0 || cookie.domain.hasSuffix("." + $0)
            }) {
                HTTPCookieStorage.shared.deleteCookie(cookie)
            }
        }
    }
}
