import Accelerate
import AVFoundation
import Foundation
import Speech
import os

/// Resumes a continuation once. Speech can call its handler again after
/// the final result (typically with an error when the task is torn
/// down), and a second resume is a fatal error.
nonisolated final class SpeechResultOnce<T: Sendable>: Sendable {
    private let continuation: OSAllocatedUnfairLock<CheckedContinuation<T, Never>?>
    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = OSAllocatedUnfairLock(initialState: continuation)
    }
    func resume(returning value: T) {
        let pending = continuation.withLock { stored in
            defer { stored = nil }
            return stored
        }
        pending?.resume(returning: value)
    }
}

// MARK: - SpeechTranscriber

/// On-device speech recognition. Zero network calls — always.
///
/// - `requiresOnDeviceRecognition = true` on every request.
/// - If the recognizer does not support on-device recognition the transcription
///   is skipped silently; `isTranscribed` stays `false`.
actor SpeechTranscriber {

    static let shared = SpeechTranscriber()

    // MARK: - Live transcription

    private var liveRequest:      SFSpeechAudioBufferRecognitionRequest?
    private var liveTask:         SFSpeechRecognitionTask?
    private var liveContinuation: AsyncStream<String>.Continuation?

    /// Returns an `AsyncStream<String>` of partial hypotheses emitted as the user speaks.
    /// Append PCM buffers via `appendBuffer(_:)`. Call `finishLive()` when recording stops.
    func startLive() async -> AsyncStream<String> {
        #if DEBUG
        dlog("[Audio] 6. SpeechTranscriber.startLive() called")
        #endif
        // Unconditional cleanup of any prior session. A leftover
        // `SFSpeechRecognitionTask` holds the recogniser and blocks
        // a new one from connecting — the `handwritingd`-daemon
        // invalidations seen in the console are exactly this
        // contention. Cancel + nil the previous task BEFORE
        // making any new request, even if the task appears finished.
        liveTask?.cancel()
        liveTask = nil
        liveRequest?.endAudio()
        liveRequest = nil
        liveContinuation?.finish()
        liveContinuation = nil

        let permission = await requestSpeechPermission()
        #if DEBUG
        dlog("[Audio] 7. speech permission granted=\(permission)")
        #endif
        guard permission, let recognizer = Self.makeSupportedRecognizer() else {
            #if DEBUG
            dlog("[Audio] 7b. no supported recognizer — bailing. permission=\(permission)")
            #endif
            return AsyncStream { $0.finish() }
        }
        #if DEBUG
        dlog("[Audio] 8. recognizer locale=\(recognizer.locale.identifier) isAvailable=\(recognizer.isAvailable) supportsOnDevice=\(recognizer.supportsOnDeviceRecognition)")
        #endif

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults   = true
        request.requiresOnDeviceRecognition  = true     // CRITICAL: no network
        request.taskHint                     = Self.currentTaskHint()
        liveRequest = request

        let (stream, continuation) = AsyncStream<String>.makeStream()
        liveContinuation = continuation

        #if DEBUG
        nonisolated(unsafe) var resultCount = 0
        #endif
        liveTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            #if DEBUG
            if let error {
                dlog("[Audio] recognitionTask error: \(error.localizedDescription)")
            }
            if let result {
                resultCount += 1
                let isFinal = result.isFinal
                let text = result.bestTranscription.formattedString
                if resultCount == 1 || resultCount % 10 == 0 || isFinal {
                    dlog("[Audio] result #\(resultCount) isFinal=\(isFinal) len=\(text.count) text=\"\(text.prefix(60))\"")
                }
            }
            #endif
            if let result {
                let text = result.bestTranscription.formattedString
                Task { await self.yieldLive(text) }
            }
            if error != nil || result?.isFinal == true {
                Task { await self.finishLive() }
            }
        }
        #if DEBUG
        dlog("[Audio] 9. recognitionTask started")
        #endif
        return stream
    }

    private func yieldLive(_ text: String) {
        liveContinuation?.yield(text)
    }

    func appendBuffer(_ buffer: AVAudioPCMBuffer) {
        liveRequest?.append(buffer)
    }

    func finishLive() {
        liveRequest?.endAudio()
        liveTask?.cancel()
        liveTask         = nil
        liveRequest      = nil
        liveContinuation?.finish()
        liveContinuation = nil
    }

    // MARK: - Post-recording file transcription

    /// Transcribe a recording on the device without saving anything.
    func transcribeFile(url: URL) async -> (text: String, segments: [TranscriptionSegment])? {
        guard let (text, words) = await recognize(url: url) else { return nil }
        return (text, words.map {
            TranscriptionSegment(word: $0.text, startTime: $0.startTime, endTime: $0.endTime, confidence: 1)
        })
    }

    /// Transcribe a recording and store the text in the `AudioContent` row
    /// `annotationId`. With `keepsFuller`, a result that misses much of the
    /// text already there is not used.
    func transcribe(url: URL, annotationId: UUID, keepsFuller: Bool = false) async {
        guard let (text, words) = await recognize(url: url), !text.isEmpty else { return }
        let timing = words.last.map { TimingMap(words: words, totalDuration: $0.endTime, version: 1) }
        await MainActor.run {
            AudioElementCommit.updateTranscript(
                contentId: annotationId, transcript: text, timingMap: timing, keepsFuller: keepsFuller
            )
        }
    }

    private func recognize(url: URL) async -> (text: String, words: [TimingMap.Word])? {
        guard await requestSpeechPermission() else { return nil }
        if #available(iOS 26.0, macOS 26.0, *),
           let output = await SpeechAnalysis.transcribe(url: url, locales: Self.locales), !output.text.isEmpty {
            return (output.text, output.words)
        }
        guard let recognizer = Self.makeSupportedRecognizer() else { return nil }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults  = false
        request.requiresOnDeviceRecognition = true      // CRITICAL: no network
        request.addsPunctuation             = true
        request.taskHint                    = Self.currentTaskHint()

        return await withCheckedContinuation { continuation in
            let cont = SpeechResultOnce<(text: String, words: [TimingMap.Word])?>(continuation)
            // `@Sendable`: Speech calls back on its own queue, so the
            // closure must not inherit this actor's isolation.
            recognizer.recognitionTask(with: request) { @Sendable result, error in
                guard let result, result.isFinal else {
                    if error != nil { cont.resume(returning: nil) }
                    return
                }
                let words = result.bestTranscription.segments.map {
                    TimingMap.Word(
                        text: $0.substring, startTime: $0.timestamp, endTime: $0.timestamp + $0.duration,
                        charStart: $0.substringRange.location, charLength: $0.substringRange.length
                    )
                }
                cont.resume(returning: (result.bestTranscription.formattedString, words))
            }
        }
    }

    // MARK: - Helpers

    private func requestSpeechPermission() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
    }

    /// Languages to try: the one chosen in Settings, the system's, US English.
    nonisolated static var locales: [Locale] {
        let chosen = UserDefaults.standard.string(forKey: "ceciliasnotes.transcription.locale") ?? ""
        return (chosen.isEmpty ? [] : [Locale(identifier: chosen)]) + [.current, Locale(identifier: "en-US")]
    }

    nonisolated static func makeSupportedRecognizer() -> SFSpeechRecognizer? {
        for locale in locales {
            if let r = SFSpeechRecognizer(locale: locale), r.supportsOnDeviceRecognition { return r }
        }
        return nil
    }

    /// Reads the user's `ceciliasnotes.transcription.quality` setting and maps it to
    /// `SFSpeechRecognitionTaskHint`. Default is `.dictation` (best accuracy for
    /// note-taking); users can switch to "fast" in Audio settings for quicker but
    /// less accurate results.
    private static func currentTaskHint() -> SFSpeechRecognitionTaskHint {
        let raw = UserDefaults.standard.string(forKey: "ceciliasnotes.transcription.quality") ?? "accurate"
        return raw == "fast" ? .search : .dictation
    }

    // MARK: - Amplitude extraction

    private func extractAmplitudes(from url: URL) async -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let reader = try? AVAssetReader(asset: asset) else { return [] }
        guard let tracks = try? await asset.load(.tracks),
              let track = tracks.first(where: { $0.mediaType == .audio })
        else { return [] }

        let settings: [String: Any] = [
            AVFormatIDKey:              Int(kAudioFormatLinearPCM),
            AVSampleRateKey:            44_100,
            AVNumberOfChannelsKey:      1,
            AVLinearPCMBitDepthKey:     32,
            AVLinearPCMIsFloatKey:      true,
            AVLinearPCMIsBigEndianKey:  false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        reader.startReading()

        let windowSize = 44_100 / 20   // 50ms at 44.1kHz
        var buffer:     [Float] = []
        var amplitudes: [Float] = []

        while reader.status == .reading {
            guard let sampleBuffer = output.copyNextSampleBuffer(),
                  let blockBuffer  = CMSampleBufferGetDataBuffer(sampleBuffer)
            else { break }

            let length = CMBlockBufferGetDataLength(blockBuffer)
            var raw    = [UInt8](repeating: 0, count: length)
            CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: &raw)

            let samples: [Float] = raw.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return [] }
                let floatPtr = base.assumingMemoryBound(to: Float.self)
                return Array(UnsafeBufferPointer(start: floatPtr, count: length / MemoryLayout<Float>.size))
            }
            buffer.append(contentsOf: samples)

            while buffer.count >= windowSize {
                let window = Array(buffer.prefix(windowSize))
                buffer.removeFirst(windowSize)
                var rms: Float = 0
                vDSP_rmsqv(window, 1, &rms, vDSP_Length(windowSize))
                amplitudes.append(min(rms * 10, 1.0))
            }
        }
        return amplitudes
    }
}
