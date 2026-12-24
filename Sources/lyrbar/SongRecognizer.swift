// Apple's on-device song recognition needs the macOS 26 SDK. Older toolchains
// build Lyrbar without it.
#if compiler(>=6.2)
import AVFoundation
import Speech

/// Turns the sound of a song into words with times, on this Mac only. Sound is
/// passed on in small pieces and never kept.
@available(macOS 26.0, *)
final class SongRecognizer {
    enum Problem: Error { case languageNotInstalled, unavailable }

    private let analyzer: SpeechAnalyzer
    private let transcriber: SpeechTranscriber
    private let format: AVAudioFormat
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let inputs: AsyncStream<AnalyzerInput>
    private var converter: AVAudioConverter?
    /// End of what was passed on, in frames of `format` since the Mac started.
    private var nextFrame: Int64?

    init(language: String) async throws {
        guard SpeechTranscriber.isAvailable else { throw Problem.unavailable }
        guard let locale = await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: language)) else { throw Problem.languageNotInstalled }
        transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                        reportingOptions: [], attributeOptions: [.audioTimeRange])
        // An app has to claim a language before it can use the installed model,
        // and can hold only a few.
        let claimed = await AssetInventory.reservedLocales
        if !claimed.contains(where: { $0.identifier == locale.identifier }) {
            if claimed.count >= AssetInventory.maximumReservedLocales, let oldest = claimed.first {
                _ = await AssetInventory.release(reservedLocale: oldest)
            }
            _ = try await AssetInventory.reserve(locale: locale)
        }
        // Never download a model unasked.
        // Right after claiming a language, its model can take a moment to show up.
        var attempts = 0
        while await AssetInventory.status(forModules: [transcriber]) != .installed {
            attempts += 1
            guard attempts < 10 else { throw Problem.languageNotInstalled }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber]) else { throw Problem.unavailable }
        self.format = format
        analyzer = SpeechAnalyzer(modules: [transcriber])
        (inputs, input) = AsyncStream.makeStream()
    }

    /// Runs until `finish()`. Times are seconds since the Mac started, the same
    /// clock as `ProcessInfo.systemUptime`.
    func run(onWord: @escaping (_ text: String, _ start: Double, _ end: Double) -> Void) async throws {
        try await analyzer.start(inputSequence: inputs)
        for try await result in transcriber.results {
            for run in result.text.runs {
                guard let range = run.audioTimeRange else { continue }
                let text = String(result.text[run.range].characters)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { onWord(text, range.start.seconds, range.end.seconds) }
            }
        }
    }

    func finish() { input.finish() }

    /// `time` is when the first frame of `buffer` plays.
    func append(_ buffer: AVAudioPCMBuffer, at time: Double) {
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
            converter?.primeMethod = .none
        }
        let ratio = format.sampleRate / buffer.format.sampleRate
        guard let converter, let output = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32)
        else { return }
        var given = false
        converter.convert(to: output, error: nil) { _, status in
            status.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : buffer
        }
        guard output.frameLength > 0 else { return }

        // Pieces follow each other exactly unless sound was really missing.
        let measured = Int64(time * format.sampleRate)
        let start = nextFrame.map { measured - $0 > Int64(format.sampleRate / 10) ? measured : $0 } ?? measured
        nextFrame = start + Int64(output.frameLength)
        input.yield(AnalyzerInput(buffer: output, bufferStartTime:
            CMTime(value: start, timescale: CMTimeScale(format.sampleRate))))
    }
}
#endif
