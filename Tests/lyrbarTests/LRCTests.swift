import XCTest
@testable import lyrbar

final class LRCTests: XCTestCase {
    func testParsesFractionsAndSortsLines() {
        let lines = LRC.parse("""
        [00:02.5]second
        [00:01.25]first
        [00:03.007]third
        """)

        XCTAssertEqual(lines.map(\.timeMs), [1_250, 2_500, 3_007])
        XCTAssertEqual(lines.map(\.text), ["first", "second", "third"])
    }

    func testExpandsMultipleTimestampsAndIgnoresMetadata() {
        let lines = LRC.parse("""
        [ar:Artist]
        [00:01.00][00:03.00]repeat
        """)

        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines.map(\.timeMs), [1_000, 3_000])
        XCTAssertEqual(lines.map(\.text), ["repeat", "repeat"])
    }

    func testKeepsInstrumentalTimestampAsAnEmptyLine() {
        let lines = LRC.parse("[00:10.00]")

        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].timeMs, 10_000)
        XCTAssertEqual(lines[0].text, "")
    }
}

