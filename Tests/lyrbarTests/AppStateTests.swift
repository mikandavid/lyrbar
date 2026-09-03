import XCTest
@testable import lyrbar

final class AppStateTests: XCTestCase {
    func testOfflineErrorHasUsefulRecoveryCopy() {
        let issue = UserFacingIssue.connection(URLError(.notConnectedToInternet))

        XCTAssertEqual(issue.category, .connection)
        XCTAssertEqual(issue.recoveryTitle, "Retry")
        XCTAssertTrue(issue.isRetryable)
        XCTAssertTrue(issue.message.localizedCaseInsensitiveContains("offline"))
    }

    func testOnlyFailureStatesAreProblems() {
        XCTAssertFalse(LyricsEngineState.idle.isProblem)
        XCTAssertFalse(LyricsEngineState.playing(track: "Teardrop").isProblem)
        XCTAssertTrue(LyricsEngineState.failed(.authenticationRequired).isProblem)
    }

    func testSpotifyFailuresMapToDistinctRecoveryStates() {
        let premium = UserFacingIssue.from(SpotifyError.premiumRequired)
        XCTAssertEqual(premium.category, .premiumRequired)

        let quota = UserFacingIssue.from(SpotifyError.quotaExceeded)
        XCTAssertEqual(quota.category, .quotaExceeded)
        XCTAssertFalse(premium.isRetryable)

        let device = UserFacingIssue.from(SpotifyError.noActiveDevice)
        XCTAssertEqual(device.category, .noActiveDevice)
        XCTAssertEqual(device.recoveryTitle, "Retry")

        let auth = UserFacingIssue.from(SpotifyError.unauthorized)
        XCTAssertEqual(auth, .authenticationRequired)
    }

    func testProviderRateLimitKeepsProviderInTitle() {
        let issue = UserFacingIssue.from(
            LyricsProviderError.rateLimited(provider: "LRCLIB", retryAfter: 2.2)
        )
        XCTAssertEqual(issue.category, .rateLimited)
        XCTAssertEqual(issue.title, "LRCLIB is busy")
        XCTAssertTrue(issue.message.contains("3 seconds"))
    }

    func testCredentialStorageFailureIsDistinctFromAppDataFailure() {
        let issue = UserFacingIssue.from(
            TokenStoreError.invalidKeychainData
        )
        XCTAssertEqual(issue.category, .credentialStorage)
        XCTAssertFalse(issue.isRetryable)

        let wrappedCredentialIssue = UserFacingIssue.from(
            AuthError.tokenStorageFailed("Keychain is unavailable")
        )
        XCTAssertEqual(wrappedCredentialIssue.category, .credentialStorage)

        let appDataIssue = UserFacingIssue.from(
            LyricsStoreError.unavailable("database unavailable")
        )
        XCTAssertEqual(appDataIssue.category, .storage)
    }

    func testSpotifyScopesCanVerifyPlaylistOwnership() {
        XCTAssertTrue(Settings.scopes.split(separator: " ").contains("user-read-private"))
    }
}
