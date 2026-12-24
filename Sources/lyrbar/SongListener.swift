import CoreAudio
import Foundation

/// `lyrbar listen <language>`: a helper process that writes the words it hears
/// in the player's sound to standard output. Being separate, it has its own
/// macOS permission, and the sound is gone as soon as it stops.
enum SongListener {
    enum Message: Equatable {
        case ready
        case word(HeardWord)
        /// The player says it plays, but only silence arrives: no permission.
        case silent
        case languageNotInstalled
        case unavailable

        /// Word times are milliseconds on the `systemUptime` clock.
        var line: String {
            switch self {
            case .ready: return "ready"
            case .word(let word): return "word\t\(word.startMs)\t\(word.endMs)\t\(word.text)"
            case .silent: return "silent"
            case .languageNotInstalled: return "language"
            case .unavailable: return "unavailable"
            }
        }

        init?(line: String) {
            let parts = line.split(separator: "\t", maxSplits: 3).map(String.init)
            switch parts.first {
            case "ready": self = .ready
            case "silent": self = .silent
            case "language": self = .languageNotInstalled
            case "unavailable": self = .unavailable
            case "word":
                guard parts.count == 4, let start = Int(parts[1]), let end = Int(parts[2]) else { return nil }
                self = .word(HeardWord(text: parts[3], startMs: start, endMs: end))
            default: return nil
            }
        }
    }

    static var isSupported: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) { return true }
        #endif
        return false
    }

    private static func send(_ message: Message) {
        try? FileHandle.standardOutput.write(contentsOf: Data((message.line + "\n").utf8))
    }

    static func run(language: String) -> Never {
        // Lyrbar holds the other end. When it quits, however that happens, so
        // does this process.
        DispatchQueue.global().async {
            while let data = try? FileHandle.standardInput.read(upToCount: 64), !data.isEmpty {}
            exit(0)
        }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            Task { await listen(language: language) }
            dispatchMain()
        }
        #endif
        send(.unavailable)
        exit(1)
    }

    #if compiler(>=6.2)
    @available(macOS 26.0, *)
    private static func listen(language: String) async {
        guard let source = PlayerProcess.current() else { exit(3) }
        do {
            let recognizer = try await SongRecognizer(language: language)
            let tap = try PlayerTap(source: source)
            var lastSound = ProcessInfo.processInfo.systemUptime
            var reportedSilence = false
            tap.onSound = { buffer, time, isSilent in
                if !isSilent {
                    lastSound = ProcessInfo.processInfo.systemUptime
                    reportedSilence = false
                }
                recognizer.append(buffer, at: time)
            }
            try tap.start()
            send(.ready)

            let watch = DispatchSource.makeTimerSource(queue: tap.queue)
            watch.schedule(deadline: .now() + 2, repeating: 2)
            watch.setEventHandler {
                // Another output device, another player, or a call in the browser.
                guard PlayerProcess.current() == source, !tap.outputChanged else { exit(3) }
                if !reportedSilence, ProcessInfo.processInfo.systemUptime - lastSound > 10 {
                    reportedSilence = true
                    send(.silent)
                }
            }
            watch.resume()
            try await recognizer.run { text, start, end in
                send(.word(HeardWord(text: text.replacingOccurrences(of: "\n", with: " "),
                                     startMs: Int(start * 1000), endMs: Int(end * 1000))))
            }
            withExtendedLifetime((watch, tap)) {}
            exit(0)
        } catch SongRecognizer.Problem.languageNotInstalled {
            send(.languageNotInstalled)
        } catch {
            send(.unavailable)
        }
        exit(1)
    }
    #endif
}

/// Property access for Core Audio objects.
enum AudioObject {
    static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         initial: T) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        value(object, selector, initial: nil as Unmanaged<CFString>?)??
            .takeRetainedValue() as String?
    }

    static func processes() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var result = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &result) == noErr else { return [] }
        return Array(result.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
}

/// The processes Spotify's sound comes from. Only these are listened to.
struct PlayerProcess: Equatable {
    var ids: [AudioObjectID]

    struct Candidate {
        var id: AudioObjectID
        var bundleID: String
        var plays: Bool
        var usesMicrophone: Bool
    }

    static let app = "com.spotify.client"
    static let browsers = [
        "com.apple.WebKit", "com.apple.Safari", "com.google.Chrome", "company.thebrowser",
        "org.mozilla.firefox", "app.zen-browser", "com.microsoft.edgemac", "com.brave.Browser",
        "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "org.chromium.Chromium",
    ]

    /// Spotify's app if it plays, otherwise the browser that plays. A browser
    /// that also uses the microphone is probably in a call and is left alone.
    static func choose(from candidates: [Candidate]) -> PlayerProcess? {
        for prefix in [app] + browsers {
            let family = candidates.filter { $0.bundleID.lowercased().hasPrefix(prefix.lowercased()) }
            let playing = family.filter(\.plays)
            guard !playing.isEmpty, !family.contains(where: \.usesMicrophone) else { continue }
            return PlayerProcess(ids: playing.map(\.id).sorted())
        }
        return nil
    }

    static func current() -> PlayerProcess? {
        choose(from: AudioObject.processes().compactMap { id in
            guard let bundleID = AudioObject.string(id, kAudioProcessPropertyBundleID) else { return nil }
            return Candidate(
                id: id, bundleID: bundleID,
                plays: AudioObject.value(id, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)) == 1,
                usesMicrophone: AudioObject.value(id, kAudioProcessPropertyIsRunningInput,
                                                  initial: UInt32(0)) == 1)
        })
    }
}
