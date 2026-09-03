import XCTest
@testable import lyrbar

final class LibraryBuilderResultTests: XCTestCase {
    func testTotalProviderFailureIsUnsuccessfulEvenWithOlderCache() {
        let result = LibraryBuilder.Result(
            added: 0, scanned: 3, totalTracks: 200, sources: "liked 3",
            failed: 3, sourceErrors: ["Lyrics: 3 lookups failed."])

        XCTAssertTrue(result.unsuccessful)
    }

    func testCleanNoLyricsResultIsStillACompletedUpdate() {
        let result = LibraryBuilder.Result(
            added: 0, scanned: 3, totalTracks: 0, sources: "liked 3")

        XCTAssertFalse(result.unsuccessful)
    }

    func testPartialFailurePreservesSuccessfulWork() {
        let result = LibraryBuilder.Result(
            added: 2, scanned: 3, totalTracks: 2, sources: "liked 3",
            failed: 1, sourceErrors: ["Lyrics: 1 lookup failed."])

        XCTAssertFalse(result.unsuccessful)
    }
}
