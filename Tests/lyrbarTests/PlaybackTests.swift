import XCTest
@testable import lyrbar

final class PlaybackTests: XCTestCase {
    private func track(_ id: String = "a", at progress: Int = 10_000, playing: Bool = true,
                       captured: TimeInterval = 100) -> NowPlaying {
        NowPlaying(trackId: id, title: "T", artist: "A", album: "B", durationMs: 200_000,
                   progressMs: progress, isPlaying: playing, artworkURL: nil, capturedAt: captured)
    }

    func testLatePollDoesNotUndoAPause() {
        let pending = PendingPlayback(trackId: "a", expires: 103, isPlaying: false)
        let local = track(at: 10_000, playing: false)
        let result = pending.reconcile(track(at: 10_400), local: local, now: 101)
        XCTAssertFalse(result.isPlaying)
        XCTAssertEqual(result.position(at: 102), 10_000)
    }

    func testServerWinsAfterTheGracePeriodAndForOtherTracks() {
        let pending = PendingPlayback(trackId: "a", expires: 103, isPlaying: false, shuffle: true)
        XCTAssertTrue(pending.reconcile(track(), local: nil, now: 103).isPlaying)
        XCTAssertFalse(pending.reconcile(track("b"), local: nil, now: 101).shuffle)
    }

    func testSeekSurvivesAStalePositionButAcceptsAMatchingOne() {
        let pending = PendingPlayback(trackId: "a", expires: 103, seek: (90_000, 100))
        let stale = pending.reconcile(track(at: 10_500, captured: 101), local: nil, now: 101)
        XCTAssertEqual(stale.position(at: 101), 91_000)
        let confirmed = pending.reconcile(track(at: 90_800, captured: 101), local: nil, now: 101)
        XCTAssertEqual(confirmed.position(at: 101), 90_800)
    }

    func testSmallClockDifferencesAreSmoothedAndSeeksAreNot() {
        XCTAssertEqual(LyricsTiming.smoothedPosition(server: 10_000, local: 10_400), 10_300)
        XCTAssertEqual(LyricsTiming.smoothedPosition(server: 60_000, local: 10_400), 60_000)
        XCTAssertEqual(LyricsTiming.smoothedPosition(server: 9_000, local: 10_400), 9_000)
        // Repeated polls with the same error converge instead of lagging forever.
        var local = 10_600
        for _ in 0..<12 { local = LyricsTiming.smoothedPosition(server: 10_000, local: local) }
        XCTAssertEqual(local, 10_000, accuracy: 30)
    }

    func testLyricsDoNotStepBackWhenTheClockWobbles() {
        let lines = [0, 5_000, 10_000].map { LyricLine(timeMs: $0, text: "x") }
        func steady(_ position: Int, current: Int?) -> Int? {
            LyricsTiming.steadyLineIndex(LyricsTiming.currentLineIndex(at: position, in: lines),
                                         current: current, at: position, in: lines)
        }
        XCTAssertEqual(steady(9_850, current: 2), 2)
        XCTAssertEqual(steady(9_000, current: 2), 1)   // a real seek back
        XCTAssertEqual(steady(10_010, current: 1), 2)
        XCTAssertEqual(steady(9_850, current: 1), 1)
        XCTAssertEqual(steady(200, current: 2), 0)
    }

    func testOutagesOfTheLoginServiceDoNotLookLikeALogout() {
        XCTAssertEqual(UserFacingIssue.from(SpotifyError.network("503")).category, .connection)
        XCTAssertEqual(UserFacingIssue.from(SpotifyError.rateLimited(retryAfter: 40)).category, .rateLimited)
        XCTAssertEqual(UserFacingIssue.from(AuthError.tokenExchangeFailed("invalid_grant")).category, .authentication)
    }

    func testDescribesWaits() {
        XCTAssertEqual(waitDescription(0.2), "1 second")
        XCTAssertEqual(waitDescription(45), "45 seconds")
        XCTAssertEqual(waitDescription(300), "5 minutes")
        XCTAssertEqual(waitDescription(80_000), "23 hours")
    }

    func testLongRateLimitsFailInsteadOfHoldingButtonsBack() async throws {
        let gate = SpotifyRateGate()
        try await gate.wait(isCommand: true)
        await gate.deferRequests(by: 3)
        do { try await gate.wait(isCommand: true); XCTFail("a late command") } catch SpotifyError.rateLimited {}
        await gate.deferRequests(by: 600)
        do { try await gate.wait(isCommand: false); XCTFail("a silent wait") } catch SpotifyError.rateLimited(let wait) {
            XCTAssertEqual(wait, 600, accuracy: 2)
        }
    }

    func testPodcastsCountAsPlaying() throws {
        let podcast = Data(#"{"is_playing":true,"item":null}"#.utf8)
        XCTAssertNil(try SpotifyClient.nowPlaying(from: podcast, capturedAt: 0))
        XCTAssertTrue(SpotifyClient.isPlaying(podcast))
        XCTAssertFalse(SpotifyClient.isPlaying(Data(#"{"is_playing":false,"item":null}"#.utf8)))
    }

    func testRecognisesClientIDs() {
        let id = "0123456789abcdef0123456789ABCDEF"
        XCTAssertEqual(SetupGuideView.clientID(from: " \(id)\n"), id.lowercased())
        for wrong in ["", "lyrbar", String(id.dropLast()), "https://developer.spotify.com/dashboard/\(id)",
                      "g123456789abcdef0123456789abcdef"] {
            XCTAssertNil(SetupGuideView.clientID(from: wrong))
        }
    }

    func testReplacesADamagedLibrary() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("lyrics.sqlite3")
        try Data(repeating: 0x41, count: 8192).write(to: file)
        let store = LyricsStore(databaseURL: file)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(try store.offsetReportingErrors("x"), 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .contains { $0.contains(".damaged-") })
    }

    @MainActor
    func testTextFieldsHavePasteAndTheOtherShortcuts() {
        let keys = AppInfo.makeMainMenu().items.flatMap { $0.submenu?.items ?? [] }.map(\.keyEquivalent)
        for key in ["x", "c", "v", "a", "z", "w", "q"] { XCTAssertTrue(keys.contains(key), key) }
    }

    func testTheBirdIsMadeOfEqualBarsOnOneFloor() {
        for index in LyrebirdArt.bars.indices {
            let bar = LyrebirdArt.bar(index)
            XCTAssertTrue(LyrebirdArt.bounds.contains(bar))
            XCTAssertEqual(bar.maxY, LyrebirdArt.floor)
            XCTAssertEqual(bar.width, LyrebirdArt.barWidth)
        }
        XCTAssertTrue(LyrebirdArt.bar(0).contains(LyrebirdArt.eye))
        XCTAssertTrue(LyrebirdArt.bounds.contains(LyrebirdArt.beakPath.boundingBoxOfPath))
    }

    @MainActor
    func testAWrappedLineFillsFromItsFirstRow() throws {
        try XCTSkipIf(PlayerTheme.reduceMotion, "nothing fills in then")
        let row = LyricRowView(line: LyricLine(timeMs: 0, text: "a line that is long enough to wrap"),
                               textSize: 23, alignment: .left)
        _ = row.fit(width: 200)
        row.setCurrent(true, distance: 0, browsing: false, animated: false)
        row.setFill(LyricFill(progress: 0.2, duration: 4, isPlaying: false))
        let sweeps = try XCTUnwrap(row.subviews.compactMap { $0.layer?.mask?.sublayers }.first)
        XCTAssertGreaterThan(sweeps.count, 1)
        XCTAssertEqual(sweeps.map(\.position.y), sweeps.map(\.position.y).sorted())
        XCTAssertEqual(sweeps[0].position.y, 0, accuracy: 1)
    }

    @MainActor
    func testTheVoiceFontNeverMixesWithAnother() {
        let voice = PlayerTheme.voiceFont(size: 23, for: "Déjà vu, señor – it’s 1984!")
        XCTAssertEqual(voice.familyName, "Funnel Display")
        XCTAssertNotEqual(PlayerTheme.voiceFont(size: 23, for: "都会 city").familyName, voice.familyName)
        XCTAssertNotEqual(PlayerTheme.voiceFont(size: 23, for: "Привет").familyName, voice.familyName)
    }

    @MainActor
    func testTheBirdTakesTheFloorOnlyDuringBreaks() {
        let row = LyricRowView(line: LyricLine(timeMs: 0, text: ""), textSize: 23, alignment: .left)
        _ = row.fit(width: 300)
        let bird = row.subviews.compactMap { $0 as? LyrebirdView }.first
        XCTAssertEqual(bird?.isHidden, true)
        row.setCurrent(true, distance: 0, browsing: false, animated: false)
        row.setFill(LyricFill(progress: 0, duration: 4, isPlaying: true))
        XCTAssertEqual(bird?.isHidden, false)
        XCTAssertEqual(bird?.mood, .singing)
        row.setFill(LyricFill(progress: 0.5, duration: 4, isPlaying: false))
        XCTAssertEqual(bird?.mood, .idle)
        row.setCurrent(false, distance: 1, browsing: false, animated: false)
        XCTAssertEqual(bird?.isHidden, true)
        let words = LyricRowView(line: LyricLine(timeMs: 0, text: "La la la"), textSize: 23, alignment: .left)
        XCTAssertFalse(words.subviews.contains { $0 is LyrebirdView })
        let note = LyricRowView(line: LyricLine(timeMs: 0, text: "♪"), textSize: 23, alignment: .left)
        XCTAssertTrue(note.subviews.contains { $0 is LyrebirdView })
    }

    func testLinesAppearBeforeTheyAreSung() {
        let lines = [(10_000, "Intro is over"), (14_000, "Next line"), (15_000, "Quick one"),
                     (18_000, ""), (30_000, "After the break")]
            .map { LyricLine(timeMs: $0.0, text: $0.1) }
        let starts = lines.indices.map { LyricsTiming.displayStart(of: $0, in: lines, leadMs: 500) }
        XCTAssertEqual(starts, [9_000,       // nothing on screen yet, so earlier
                                13_500,
                                14_700,      // leaves the short line most of its time
                                18_000,      // a break must not cut off the last words
                                29_000])
        XCTAssertNil(LyricsTiming.displayLineIndex(at: 8_999, in: lines, leadMs: 500))
        XCTAssertEqual(LyricsTiming.displayLineIndex(at: 13_499, in: lines, leadMs: 500), 0)
        XCTAssertEqual(LyricsTiming.displayLineIndex(at: 13_500, in: lines, leadMs: 500), 1)
        for position in stride(from: 0, to: 40_000, by: 10) {
            XCTAssertEqual(LyricsTiming.displayLineIndex(at: position, in: lines, leadMs: 0),
                           LyricsTiming.currentLineIndex(at: position, in: lines))
        }
    }

    func testDecodesFullPlaybackState() throws {
        let json = """
        {"is_playing":true,"progress_ms":1200,"shuffle_state":true,"repeat_state":"track",
         "device":{"id":"d","name":"MacBook Air","type":"Computer","volume_percent":62,"supports_volume":true},
         "item":{"id":"x","name":"Harbour Lights","duration_ms":215000,"artists":[{"name":"Mara Voss"}],
                 "album":{"name":"Slow Weather","images":[{"url":"big","width":640},{"url":"small","width":64}]}}}
        """
        let result = try XCTUnwrap(SpotifyClient.nowPlaying(from: Data(json.utf8), capturedAt: 5))
        XCTAssertTrue(result.shuffle)
        XCTAssertEqual(result.repeatMode, .track)
        XCTAssertEqual(result.device?.volumePercent, 62)
        XCTAssertEqual(result.artworkURL, "small")

        let ad = try SpotifyClient.nowPlaying(from: Data(#"{"is_playing":true,"item":null}"#.utf8),
                                              capturedAt: 5)
        XCTAssertNil(ad)
    }

    func testRepeatStepsThroughAllModes() {
        XCTAssertEqual(RepeatMode.off.next, .context)
        XCTAssertEqual(RepeatMode.context.next, .track)
        XCTAssertEqual(RepeatMode.track.next, .off)
    }

    func testLikingIsOptionalForExistingLogins() {
        XCTAssertTrue(Settings.scopes.split(separator: " ").contains("user-library-modify"))
        XCTAssertLessThan(Settings.currentAuthorizationVersion, Settings.grantedAuthorizationVersion)
    }

    func testFillDoesNotCrawlThroughAnInstrumentalBreak() {
        XCTAssertLessThan(LyricFill.singingDuration(windowMs: 30_000, characters: 20), 3)
        XCTAssertEqual(LyricFill.singingDuration(windowMs: 2_000, characters: 60), 1.76, accuracy: 0.01)
    }
}

final class DeviceFallbackTests: XCTestCase {
    private typealias Device = SpotifyClient.Device
    private let mac = Device(id: "mac", name: "Mac", type: "Computer", isActive: false, volumePercent: nil)
    private let speaker = Device(id: "spk", name: "Kitchen", type: "Speaker", isActive: false, volumePercent: nil)
    private func last(_ id: String?, _ name: String, _ type: String) -> PlaybackDevice {
        PlaybackDevice(id: id, name: name, type: type, volumePercent: nil, supportsVolume: false)
    }

    func testPicksTheKnownDeviceAndNeverGuesses() {
        let both = [speaker, mac]
        XCTAssertEqual(SpotifyClient.device(for: last("mac", "Mac", "Computer"), in: both)?.id, "mac")
        XCTAssertEqual(SpotifyClient.device(for: last("old", "Mac", "Computer"), in: both)?.id, "mac")
        XCTAssertNil(SpotifyClient.device(for: last("tv", "TV", "TV"), in: both))
        XCTAssertNil(SpotifyClient.device(for: last("tv", "TV", "TV"), in: [speaker]))
        XCTAssertNil(SpotifyClient.device(for: nil, in: both))
        XCTAssertEqual(SpotifyClient.device(for: nil, in: [mac])?.id, "mac")
    }

    func testRepeatsACommandOnceForTheLastDevice() async throws {
        for rejection in [SpotifyError.noActiveDevice, .http(404, "Player command failed")] {
            var sent: [String?] = []
            try await SpotifyClient.withDeviceFallback(
                last: last("mac", "Mac", "Computer"), devices: { [speaker, mac] }
            ) { id in
                sent.append(id)
                if id == nil { throw rejection }
            }
            XCTAssertEqual(sent, [nil, "mac"])
        }
    }

    func testNeverRepeatsACommandThatMayHaveWorked() async {
        var sent = 0
        do {
            try await SpotifyClient.withDeviceFallback(
                last: last("mac", "Mac", "Computer"), devices: { [mac] }
            ) { _ in
                sent += 1
                throw SpotifyError.network("lost")
            }
            XCTFail("must report the failure")
        } catch {}
        XCTAssertEqual(sent, 1)
    }

    func testAPausedSongStaysWhenSpotifyForgetsIt() {
        var song = NowPlaying(trackId: "1", title: "Song", artist: "Artist", album: "", durationMs: 200_000,
                              progressMs: 0, isPlaying: false, artworkURL: nil, capturedAt: 0)
        XCTAssertEqual(LyricsEngine.believable(nil, playsOther: false, local: song), song)
        XCTAssertNil(LyricsEngine.believable(nil, playsOther: true, local: song))
        song.isPlaying = true
        XCTAssertNil(LyricsEngine.believable(nil, playsOther: false, local: song))
    }
}

final class ArtworkPaletteTests: XCTestCase {
    func testColorsStayLegibleForEveryHue() {
        for step in 0..<36 {
            for saturation in [0, 0.3, 1.0] {
                let palette = ArtworkPalette(hue: Double(step) / 36, saturation: saturation)
                for dark in [true, false] {
                    let surface = palette.surface(dark: dark)
                    let ink = dark ? RGBColor(red: 1, green: 1, blue: 1)
                        : RGBColor(red: 0.08, green: 0.08, blue: 0.08)
                    XCTAssertGreaterThan(ink.contrast(with: surface), 7)
                    XCTAssertGreaterThan(palette.accent(dark: dark).contrast(with: surface), 3,
                                         "hue \(step * 10), saturation \(saturation), dark \(dark)")
                }
            }
        }
    }

    func testFindsTheDominantColorAndIgnoresGray() throws {
        let red = ArtworkPalette.extract(from: try image { x, _ in x < 12 ? (0.85, 0.15, 0.1) : (0.02, 0.02, 0.02) })
        XCTAssertTrue(red.hue < 0.04 || red.hue > 0.96, "hue \(red.hue)")
        let gray = ArtworkPalette.extract(from: try image { x, y in
            let v = Double(x + y) / 80; return (v, v, v)
        })
        XCTAssertEqual(gray, .neutral)
    }

    private func image(_ color: (Int, Int) -> (Double, Double, Double)) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for x in 0..<40 {
            for y in 0..<40 {
                let (r, g, b) = color(x, y)
                context.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
                context.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return try XCTUnwrap(context.makeImage())
    }
}
