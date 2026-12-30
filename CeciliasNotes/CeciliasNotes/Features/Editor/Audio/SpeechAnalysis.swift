@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech

/// Receives microphone audio while recording.
nonisolated protocol LiveAudioSink: Sendable {
    func append(_ buffer: AVAudioPCMBuffer)
}

/// Apple's newer speech engine. It marks text as final once instead of
/// revising it, so nothing is repeated, and it is made for long
/// recordings. Audio stays on the device.
@available(iOS 26.0, macOS 26.0, *)
nonisolated enum SpeechAnalysis {
    struct Output: Sendable {
        var text = ""
        var words: [TimingMap.Word] = []
        private var end: TimeInterval = 0

        mutating func add(_ result: Speech.SpeechTranscriber.Result) {
            let start = result.range.start.seconds
            let paragraph = !text.isEmpty && start - end >= LiveTranscriptMerger.paragraphPause
            var isFirst = true
            for run in result.text.runs {
                var piece = String(result.text[run.range].characters)
                if isFirst, text.isEmpty || paragraph {
                    piece = (text.isEmpty ? "" : "\n") + piece.drop(while: \.isWhitespace)
                }
                isFirst = false
                let offset = text.utf16.count
                text += piece
                guard let time = run.audioTimeRange else { continue }
                let word = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !word.isEmpty else { continue }
                let lead = piece.prefix(while: \.isWhitespace).utf16.count
                words.append(TimingMap.Word(
                    text: word, startTime: time.start.seconds, endTime: time.end.seconds,
                    charStart: offset + lead, charLength: word.utf16.count
                ))
            }
            end = result.range.end.seconds
        }
    }

    /// `nil` when the engine can't be used now. If only the language model
    /// is missing it is fetched from Apple for next time.
    static func makeTranscriber(locales: [Locale], live: Bool) async -> Speech.SpeechTranscriber? {
        guard Speech.SpeechTranscriber.isAvailable else { return nil }
        for wanted in locales {
            guard let locale = await Speech.SpeechTranscriber.supportedLocale(equivalentTo: wanted) else { continue }
            let transcriber = Speech.SpeechTranscriber(
                locale: locale, transcriptionOptions: [],
                reportingOptions: live ? [.volatileResults] : [],
                attributeOptions: [.audioTimeRange]
            )
            do {
                if let download = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    Task.detached(priority: .utility) { try? await download.downloadAndInstall() }
                    return nil
                }
                return transcriber
            } catch {
                return nil
            }
        }
        return nil
    }

    static func transcribe(url: URL, locales: [Locale]) async -> Output? {
        guard let transcriber = await makeTranscriber(locales: locales, live: false),
              let file = try? AVAudioFile(forReading: url) else { return nil }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let reading = Task {
            var output = Output()
            for try await result in transcriber.results { output.add(result) }
            return output
        }
        do {
            if let last = try await analyzer.analyzeSequence(from: file) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            return try await reading.value
        } catch {
            await analyzer.cancelAndFinishNow()
            reading.cancel()
            return nil
        }
    }
}

/// Live transcription with `SpeechAnalysis`.
///
/// `@unchecked Sendable`: `converter` is only used by `append`, which the
/// capture actor calls one buffer at a time; the rest never changes.
@available(iOS 26.0, macOS 26.0, *)
nonisolated final class LiveSpeechSession: LiveAudioSink, @unchecked Sendable {
    private let analyzer: SpeechAnalyzer
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let format: AVAudioFormat
    private let reading: Task<Void, Never>
    private var converter: AVAudioConverter?

    /// `onText` gets the whole text of this session each time it changes;
    /// `onFailure` is called if the engine stops by itself.
    static func start(
        locales: [Locale],
        onText: @escaping @MainActor @Sendable (String) -> Void,
        onFailure: @escaping @MainActor @Sendable () -> Void
    ) async -> LiveSpeechSession? {
        guard let transcriber = await SpeechAnalysis.makeTranscriber(locales: locales, live: true),
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        else { return nil }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        do { try await analyzer.start(inputSequence: stream) } catch { return nil }
        let reading = Task {
            var final = SpeechAnalysis.Output()
            do {
                for try await result in transcriber.results {
                    var shown = final
                    shown.add(result)
                    if result.isFinal { final = shown }
                    await onText(shown.text)
                }
            } catch {
                if !Task.isCancelled { await onFailure() }
            }
        }
        return LiveSpeechSession(analyzer: analyzer, input: input, format: format, reading: reading)
    }

    private init(
        analyzer: SpeechAnalyzer, input: AsyncStream<AnalyzerInput>.Continuation,
        format: AVAudioFormat, reading: Task<Void, Never>
    ) {
        self.analyzer = analyzer
        self.input = input
        self.format = format
        self.reading = reading
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        if buffer.format == format {
            input.yield(AnalyzerInput(buffer: buffer))
            return
        }
        // The microphone's format can change during a recording.
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
        }
        let capacity = Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate + 64
        guard let converter,
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity))
        else { return }
        nonisolated(unsafe) var next: AVAudioPCMBuffer? = buffer
        converter.convert(to: output, error: nil) { _, status in
            defer { next = nil }
            status.pointee = next == nil ? .noDataNow : .haveData
            return next
        }
        if output.frameLength > 0 { input.yield(AnalyzerInput(buffer: output)) }
    }

    /// Process what was recorded and deliver the last text, within 3 s.
    func finish() async {
        input.finish()
        let timeout = Task { [analyzer, reading] in
            try await Task.sleep(for: .seconds(3))
            reading.cancel()
            await analyzer.cancelAndFinishNow()
        }
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await reading.value
        timeout.cancel()
    }
}
