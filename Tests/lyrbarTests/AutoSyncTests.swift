import XCTest
@testable import lyrbar

final class AutoSyncTests: XCTestCase {
    private let texts = ["When I drop a plate", "I sweep the shards of glass", "Nobody told the garden",
                         "Winter comes around too soon", "Leave a candle burning", "Every road leads home",
                         "Paper boats and lanterns", "Drifting past the harbour lights"]
    private var lines: [LyricLine] {
        texts.enumerated().map { LyricLine(timeMs: 10_000 + $0.offset * 4000, text: $0.element) }
    }
    /// The lines as sung `late` ms after their lyric time, 300 ms a word.
    private func sung(_ lines: [LyricLine], late: Int) -> [HeardWord] {
        lines.flatMap { line in
            line.text.split(separator: " ").enumerated().map { index, word in
                HeardWord(text: String(word), startMs: line.timeMs + late + index * 300,
                          endMs: line.timeMs + late + index * 300 + 280)
            }
        }
    }

    func testFindsHowFarLyricsAreOff() throws {
        for late in [-3000, -700, 0, 900, 4000] {
            let estimate = try XCTUnwrap(LyricsSync.estimate(heard: sung(lines, late: late), lines: lines))
            XCTAssertEqual(estimate.offsetMs, -late, accuracy: 60)
            XCTAssertEqual(estimate.lineCount, lines.count)
        }
    }

    func testStaysUndecidedWithoutEnoughEvidence() {
        XCTAssertNil(LyricsSync.estimate(heard: [], lines: lines))
        XCTAssertNil(LyricsSync.estimate(heard: sung(Array(lines.prefix(3)), late: 900), lines: lines))
        // Another song, or someone talking.
        let other = lines.map { LyricLine(timeMs: $0.timeMs, text: "the news today is about something else") }
        XCTAssertNil(LyricsSync.estimate(heard: sung(other, late: 0), lines: lines))
        // The same line over and over fits at several distances.
        let chorus = (0..<8).map { LyricLine(timeMs: $0 * 2000, text: "Around the world again") }
        let part = Array(chorus[2..<6])
        if let estimate = LyricsSync.estimate(heard: sung(part, late: 0), lines: chorus) {
            XCTAssertEqual(estimate.offsetMs, 0, accuracy: 300)
        }
    }

    func testComparesWordsWithoutAccentsAndPunctuation() {
        XCTAssertEqual(LyricsSync.tokens("Don’t stop, Zoë—Größe!"), LyricsSync.tokens("dont STOP zoe Größe"))
        XCTAssertEqual(LyricsSync.tokens("君の名は"), ["君", "の", "名", "は"])
    }

    private func replay(late: Int, current: Int = 0) -> [(at: Int, offset: Int)] {
        var judge = AutoSync.Judge(), offset = current, decisions: [(Int, Int)] = []
        for word in sung(lines, late: late) {
            // Song started 500 s after the Mac.
            let onClock = HeardWord(text: word.text, startMs: word.startMs + 500_000, endMs: word.endMs + 500_000)
            if let new = judge.hear(onClock, origin: 500_000, lines: lines, current: offset) {
                if new != offset { decisions.append((word.endMs, new)) }
                offset = new
            }
        }
        return decisions
    }

    func testCorrectsClearErrorsOnceAndLeavesSmallOnesAlone() {
        XCTAssertTrue(replay(late: 0).isEmpty)
        XCTAssertTrue(replay(late: -350).isEmpty)
        XCTAssertTrue(replay(late: 700).isEmpty, "early lyrics are left alone for longer")
        XCTAssertEqual(replay(late: -700).first?.offset ?? 0, 700, accuracy: 60)
        XCTAssertTrue(replay(late: 2000, current: -2000).isEmpty)
        let decisions = replay(late: 2000)
        XCTAssertEqual(decisions.count, 1)
        XCTAssertEqual(decisions.first?.offset ?? 0, -2000, accuracy: 60)
    }

    func testListensOnlyToThePlayer() {
        func process(_ id: UInt32, _ bundle: String, plays: Bool = true, mic: Bool = false) -> PlayerProcess.Candidate {
            .init(id: id, bundleID: bundle, plays: plays, usesMicrophone: mic)
        }
        let spotify = process(1, "com.spotify.client")
        let arc = process(2, "company.thebrowser.browser.helper")
        XCTAssertEqual(PlayerProcess.choose(from: [arc, spotify])?.ids, [1])
        XCTAssertEqual(PlayerProcess.choose(from: [arc, process(1, "com.spotify.client", plays: false)])?.ids, [2])
        // A call in the browser, even in another of its processes.
        XCTAssertNil(PlayerProcess.choose(from: [arc, process(3, "company.thebrowser.Browser", plays: false, mic: true)]))
        XCTAssertNil(PlayerProcess.choose(from: [process(4, "us.zoom.xos"), process(5, "com.apple.Music")]))
    }

    func testHelperMessagesSurviveTheTrip() {
        for message: SongListener.Message in [.ready, .silent, .languageNotInstalled, .unavailable,
                                              .word(HeardWord(text: "tab\there", startMs: 5, endMs: 90))] {
            XCTAssertEqual(SongListener.Message(line: message.line), message)
        }
        XCTAssertNil(SongListener.Message(line: "word\tx\t2\tno"))
    }
}
