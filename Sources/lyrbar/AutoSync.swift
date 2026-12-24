import Foundation
import NaturalLanguage

/// Experimental: listens along while a song plays on this Mac and corrects the
/// timing of its lyrics when they are clearly off.
@MainActor
final class AutoSync {
    enum Status: Equatable {
        case off, waiting, listening, inSync, corrected(Int)
        case handTuned, noPermission, languageNotInstalled(String), unavailable

        var text: String {
            switch self {
            case .off: return ""
            case .waiting: return "Waiting for a song with synced lyrics to play on this Mac."
            case .listening: return "Listening to this song…"
            case .inSync: return "This song’s lyrics are in sync."
            case .corrected(let ms):
                return String(format: "Shows this song’s lyrics %.1f s %@.",
                              Double(abs(ms)) / 1000, ms > 0 ? "earlier" : "later")
            case .handTuned: return "You set this song’s timing yourself, so auto-sync leaves it alone."
            case .noPermission:
                return "No sound arrives. Allow lyrbar in System Settings → Privacy & Security → Screen & System Audio Recording."
            case .languageNotInstalled(let code):
                let name = Locale.current.localizedString(forLanguageCode: code) ?? code
                return "Speech recognition for \(name) is not installed on this Mac."
            case .unavailable: return "Auto-sync is not available on this Mac."
            }
        }
    }

    /// Collects what was heard and decides when a correction is due.
    struct Judge {
        /// The start of singing cannot be told much more exactly than this, and
        /// smaller errors do not disturb singing along.
        static let late = 400
        /// Lyrics that come early are easy to live with, late ones are not.
        static let early = 800
        static let memory = 45_000
        private(set) var words: [HeardWord] = []
        private var proposal: (offset: Int, atMs: Int)?

        mutating func reset() { words = []; proposal = nil }

        /// Word times are on the `systemUptime` clock. `origin` is when the song
        /// would have started on it. Returns the offset in effect from now on, or
        /// nil while undecided.
        mutating func hear(_ word: HeardWord, origin: Int, lines: [LyricLine], current: Int) -> Int? {
            words.append(word)
            words.removeAll { $0.endMs < word.endMs - Self.memory }
            let heard = words.map {
                HeardWord(text: $0.text, startMs: $0.startMs - origin, endMs: $0.endMs - origin)
            }
            guard let estimate = LyricsSync.estimate(heard: heard, lines: lines) else { return nil }
            let error = estimate.offsetMs - current
            guard error > Self.late || error < -Self.early else {
                proposal = nil
                return current
            }
            // Has to hold for a few more seconds of singing.
            guard let first = proposal, abs(first.offset - estimate.offsetMs) <= 300 else {
                proposal = (estimate.offsetMs, word.endMs)
                return nil
            }
            guard word.endMs - first.atMs >= 3000 else { return nil }
            proposal = nil
            return estimate.offsetMs
        }
    }

    private let engine: LyricsEngine
    var onChange: (() -> Void)?
    private(set) var status: Status = .off { didSet { if status != oldValue { onChange?() } } }

    private var listener: ListenerProcess?
    private var judge = Judge()
    private var song: String?
    private var language: String?
    private var origin: Int?
    /// Nothing heard before this belongs to what plays now.
    private var validFromMs = 0
    private var found: [String: Int] = [:]
    private var missingLanguages: Set<String> = []
    private var retryAt: TimeInterval = 0
    private var retryDelay: TimeInterval = 10
    private var pausedSince: TimeInterval?

    init(engine: LyricsEngine) { self.engine = engine }

    /// Call whenever playback, lyrics, or the setting may have changed.
    func update() {
        guard Settings.shared.autoSync, SongListener.isSupported else {
            stopListening()
            song = nil
            found = [:]
            missingLanguages = []
            retryAt = 0
            engine.setAutoOffset(0)
            status = .off
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let lyrics = engine.current.flatMap { $0.synced ? $0.fingerprint : nil }
        let key = engine.nowPlaying.flatMap { track in lyrics.map { track.trackId + "/" + $0 } }
        if key != song {
            song = key
            forget()
            language = key == nil ? nil : Self.language(of: engine.lines)
            engine.setAutoOffset(key.flatMap { found[$0] } ?? 0)
            if key != nil { status = .listening }
        }
        followClock()

        guard let track = engine.nowPlaying, song != nil, let language,
              track.device.map({ $0.type.lowercased() == "computer" }) ?? true else {
            stopListening()
            status = .waiting
            return
        }
        guard engine.currentOffsetMs == 0 else {
            stopListening()
            engine.setAutoOffset(0)
            status = .handTuned
            return
        }
        guard !missingLanguages.contains(language) else {
            stopListening()
            status = .languageNotInstalled(language)
            return
        }
        guard track.isPlaying else {
            // Survives a short pause without starting over.
            if now - (pausedSince ?? now) > 20 { stopListening() }
            pausedSince = pausedSince ?? now
            return
        }
        pausedSince = nil
        if listener?.language != language { stopListening() }
        if listener == nil, now >= retryAt { startListening(language) }
        if status == .waiting || status == .handTuned || status == .off { status = .listening }
    }

    private func forget() {
        judge.reset()
        validFromMs = Int(ProcessInfo.processInfo.systemUptime * 1000)
    }

    /// Notices seeks and pauses, after which earlier words no longer fit.
    private func followClock() {
        guard let track = engine.nowPlaying, track.isPlaying else {
            origin = nil
            return
        }
        let current = Int(track.capturedAt * 1000) - track.progressMs
        if origin.map({ abs($0 - current) > 700 }) ?? true { forget() }
        origin = current
    }

    private func startListening(_ language: String) {
        let process = ListenerProcess(language: language)
        process.onMessage = { [weak self, weak process] message in
            guard let self, let process, process === self.listener else { return }
            self.receive(message)
        }
        process.onExit = { [weak self, weak process] in
            guard let self, let process, process === self.listener else { return }
            self.listener = nil
            // The next playback update tries again.
            self.retryAt = ProcessInfo.processInfo.systemUptime + self.retryDelay
            self.retryDelay = min(300, self.retryDelay * 2)
        }
        guard process.start() else {
            status = .unavailable
            retryAt = .infinity
            return
        }
        listener = process
    }

    func stopListening() {
        listener?.stop()
        listener = nil
    }

    private func receive(_ message: SongListener.Message) {
        switch message {
        case .ready: break
        case .silent: status = .noPermission
        case .languageNotInstalled:
            if let language = listener?.language {
                missingLanguages.insert(language)
                status = .languageNotInstalled(language)
            }
        case .unavailable: status = .unavailable
        case .word(let word):
            retryDelay = 10
            followClock()
            guard let origin, let song, word.startMs >= validFromMs else { return }
            if status == .noPermission { status = .listening }
            guard let offset = judge.hear(word, origin: origin, lines: engine.lines,
                                          current: engine.autoOffsetMs) else { return }
            if offset != engine.autoOffsetMs {
                AppLog.lyrics.info("auto-sync: \(offset) ms")
                engine.setAutoOffset(offset)
            }
            found[song] = offset
            status = offset == 0 ? .inSync : .corrected(offset)
        }
    }

    static func language(of lines: [LyricLine]) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(lines.map(\.text).joined(separator: "\n"))
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first,
              best.value > 0.6 else { return nil }
        return best.key.rawValue
    }
}

/// Runs `lyrbar listen` and reads its messages.
@MainActor
final class ListenerProcess {
    let language: String
    var onMessage: ((SongListener.Message) -> Void)?
    var onExit: (() -> Void)?
    private var pid: pid_t = 0
    private var input: FileHandle?
    private var output: FileHandle?
    private var exitSource: DispatchSourceProcess?
    private var unread = Data()

    init(language: String) { self.language = language }

    func start() -> Bool {
        guard let program = Bundle.main.executablePath,
              // macOS ties permissions to the app a program was started from,
              // which is the terminal here. The helper has to answer for itself:
              // the terminal must not end up with access to the sound.
              let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2),
                                 "responsibility_spawnattrs_setdisclaim") else { return false }
        typealias SetDisclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        guard unsafeBitCast(symbol, to: SetDisclaim.self)(&attributes, 1) == 0 else { return false }
        // Passes on nothing but the two pipes and standard error.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

        let toChild = Pipe(), fromChild = Pipe()
        var files: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&files)
        defer { posix_spawn_file_actions_destroy(&files) }
        posix_spawn_file_actions_adddup2(&files, toChild.fileHandleForReading.fileDescriptor, 0)
        posix_spawn_file_actions_adddup2(&files, fromChild.fileHandleForWriting.fileDescriptor, 1)
        posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0)

        var arguments: [UnsafeMutablePointer<CChar>?] =
            ([program, "listen", language] as [String]).map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        guard posix_spawn(&pid, program, &files, &attributes, &arguments, environ) == 0 else { return false }
        try? toChild.fileHandleForReading.close()
        try? fromChild.fileHandleForWriting.close()
        input = toChild.fileHandleForWriting
        output = fromChild.fileHandleForReading

        fromChild.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.read(data) } }
        }
        let child = pid
        let source = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            var status: Int32 = 0
            waitpid(child, &status, 0)
            source.cancel()
            MainActor.assumeIsolated {
                self?.exitSource = nil
                self?.onExit?()
            }
        }
        source.resume()
        exitSource = source
        return true
    }

    private func read(_ data: Data) {
        unread.append(data)
        while let end = unread.firstIndex(of: 10) {
            let line = String(decoding: unread[unread.startIndex..<end], as: UTF8.self)
            unread = Data(unread[(end + 1)...])
            if let message = SongListener.Message(line: line) { onMessage?(message) }
        }
    }

    /// The helper quits when its input closes.
    func stop() {
        onMessage = nil
        onExit = nil
        output?.readabilityHandler = nil
        try? input?.close()
        input = nil
    }
}
