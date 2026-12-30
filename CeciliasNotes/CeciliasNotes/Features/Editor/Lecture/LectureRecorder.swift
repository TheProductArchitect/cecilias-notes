import Accelerate
@preconcurrency import AVFoundation
import Combine
import Foundation
@preconcurrency import Speech
#if canImport(UIKit)
import UIKit
#endif

/// Step 5: `LectureRecorder.stop()` no longer returns a
/// `LectureRecord` (entity removed in the audio-consolidation
/// commit). It returns this plain struct so the editor's
/// `endLectureMode` can hand the file + transcript + duration off
/// to `AudioElementCommit` for V6 `PageElement(.audio)` creation.
/// Title isn't stored on `AudioContent` in V6 — preserved here so a
/// future UI surface (e.g. a per-element label) can pick it up.
struct LectureRecorderResult {
    let recordId: UUID
    let audioURL: URL
    let transcript: String
    let durationSeconds: Double
    let title: String
}

/// Owns the long-form lecture recording lifecycle:
///   • AVAudioEngine tap writes PCM into an `AVAudioFile` (the
///     permanent `.m4a`) and simultaneously feeds an
///     `SFSpeechAudioBufferRecognitionRequest` for live transcript.
///   • Recognition tasks time out around 60 s. When one completes
///     while we're still recording, we **silently start a fresh
///     request** with no break in the audio capture — the user sees
///     a continuous transcript even though the underlying tasks
///     have rotated. Without this, transcripts stop after the first
///     minute and Apple offers no toggle to make it longer.
///   • Background audio continues because `UIBackgroundModes`
///     includes `audio` and we configure the session with
///     `.playAndRecord / .voiceRecording`. **Speech recognition
///     does NOT run in the background — Apple constraint.** When
///     the app backgrounds we pause recognition (audio keeps
///     recording); on foreground we start a fresh recognition
///     request and the transcript resumes. The gap is acceptable
///     because the full audio file is intact; Pass B's final
///     refinement pass over the saved `.m4a` fills those gaps.
///   • Pause / resume stop and restart both engine and recognition;
///     the elapsed timer pauses with them. Audio writes are paused
///     too — the resulting `.m4a` does not include silent intervals.
///
/// **No network, no third-party.** `requiresOnDeviceRecognition`
/// is set on every request; if the device doesn't support on-device
/// recognition for the chosen locale we fall through to the live
/// engine without a transcript (audio still records correctly).
@MainActor
final class LectureRecorder: ObservableObject {

    // MARK: Published state

    @Published private(set) var isRecording:     Bool    = false
    @Published private(set) var isPaused:        Bool    = false
    @Published         var liveTranscript:       String  = ""
    @Published         var title:                String  = ""
    @Published private(set) var elapsedSeconds:  Double  = 0
    @Published private(set) var audioLevel:      Float   = 0
    /// Audio is being recorded but nothing is transcribing it.
    @Published private(set) var transcriptUnavailable = false

    static var transcriptUnavailableMessage: String {
        SFSpeechRecognizer.authorizationStatus() == .authorized
            ? "Recording without a live transcript: speech recognition isn't working for this language on this device right now. The audio is still being recorded."
            : "Recording without a transcript. Allow Speech Recognition in Settings to get one; speech is only ever processed on this device."
    }

    // MARK: Identity

    /// The page we're recording on. Set in `start(pageId:)`, used
    /// to build the eventual `LectureRecord` and to soft-cancel an
    /// in-flight recording if the user navigates away.
    private(set) var pageId: UUID?
    /// The notebook the recording belongs to. Denormalised onto the
    /// `LectureRecord` so the V5 schema can purge all records under
    /// a notebook without joining through pages.
    private(set) var notebookId: UUID?
    private var recordId: UUID = UUID()
    private var startedAt: Date = .distantPast

    // MARK: Audio infrastructure

    private var engine: AVAudioEngine?
    private var outputURL: URL?

    /// Non-isolated actor that owns `AVAudioFile` writes and the
    /// currently-active speech request. The audio engine's `installTap`
    /// callback runs on an internal queue, not the main actor; under
    /// Swift 6 strict concurrency the previous `weakSelf?.audioFile`
    /// access would warn for crossing actor isolation. Pulling those
    /// two references into a dedicated actor lets the tap dispatch a
    /// single `Task { await capture.handle(...) }` per buffer without
    /// touching MainActor state.
    private let capture = AudioCaptureActor()

    // MARK: Speech infrastructure

    private var recogniser: SFSpeechRecognizer?
    private var currentTask: SFSpeechRecognitionTask?

    /// Re-entrancy guard for `rotateRecognitionTaskIfStillRecording`.
    /// The recognition result handler can fire multiple times in
    /// rapid succession around a session boundary (final partial
    /// then `.isFinal=true` then a daemon-error callback); without
    /// this guard a second rotation can race the first and create
    /// two competing tasks. The `handwritingd` daemon then kills
    /// both — the source of the "transcript appears then
    /// disappears after one line" symptom.
    private var isRotatingRecognition: Bool = false
    /// Recognition tasks in a row that failed at once without hearing
    /// anything. A broken speech model fails like this forever; without
    /// a limit the app restarted it several times a second, silently.
    private var quickFailures = 0
    private var taskStartedAt: Date = .distantPast
    private static let maxQuickFailures = 5
    /// Transcripts accumulate across recognition sessions. The live
    /// transcript surfaced to the UI is `committedTranscript +
    /// (current task's running best transcription)`. When a task
    /// completes, its final best transcription is appended to
    /// `committedTranscript` and a fresh request begins.
    private var committedTranscript: String = ""
    /// The most recent partial string delivered by the *current*
    /// recognition task. The on-device recogniser can drop its prior
    /// context after a pause and restart its hypothesis from scratch
    /// within the same task (e.g. "…record an audio" → "Hi my name
    /// is…"). That looks like the transcript jumping backwards. We
    /// track the last partial so `ingestPartial` can detect the reset
    /// and fold the prior text into `committedTranscript` instead of
    /// losing it. Reset to "" whenever a new task starts.
    private var lastSessionPartial: String = ""
    /// Silence longer than this before a new utterance starts a new
    /// PARAGRAPH in the transcript instead of just a new line — the
    /// speaker moving to a new thought should read as one.
    private static let paragraphPauseSeconds: TimeInterval = 2.5
    /// Pause length that makes a diverging partial read as a NEW
    /// utterance (fold the previous one into committed) rather than
    /// an in-place revision of the current one. Deliberately well
    /// under `paragraphPauseSeconds`: this guards against losing
    /// words, not paragraph layout. In-train revisions arrive well
    /// under a second apart.
    private static let resetPauseSeconds: TimeInterval = 1.2
    /// When the last partial arrived — the gap to the next one is
    /// the silence that separates utterances.
    private var lastPartialArrivalAt: Date = .distantPast
    /// Separator between `committedTranscript` and the CURRENT
    /// utterance. Decided once when the utterance begins (from the
    /// measured pause) and reused on every recompose + at fold time,
    /// so the break doesn't flicker as partials revise.
    ///
    /// Default is a SPACE: recogniser utterance boundaries are noisy
    /// (hypothesis resets fire mid-sentence), so "not sure" must read
    /// as continuous prose — a newline on every boundary produced
    /// choppy one-line-per-phrase transcripts. Only a real pause
    /// (`paragraphPauseSeconds`) breaks the flow, and then as a full
    /// paragraph.
    private var currentUtteranceSeparator = " "

    // MARK: Timer + lifecycle observers

    private var elapsedTimer: Timer?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    /// Observes `AVAudioEngineConfigurationChange`. Starting live
    /// speech recognition spins up an on-device audio unit that
    /// reconfigures the audio graph and stops the engine; without a
    /// restart here the engine dies ~500ms after `start()`, never
    /// fires a tap, and the `.m4a` is a header-only stub.
    private var engineConfigObserver: NSObjectProtocol?

    nonisolated private static let tapBufferSize: AVAudioFrameCount = 4_096

    // MARK: - Public lifecycle

    /// Start recording on `pageId`. Creates the audio file,
    /// configures the session, sets up the engine tap + speech
    /// request, starts the elapsed timer. Inserts a draft
    /// `LectureRecord` into the store immediately so a crash mid-
    /// recording doesn't lose the page binding.
    ///
    /// `notebookId` lives separately on the call so the audio file
    /// can be placed under the notebook's existing `audio/`
    /// directory (where it reaper-purges with the notebook).
    func start(pageId: UUID, notebookId: UUID) async throws {
        guard !isRecording else { return }
        #if DEBUG
        if Self.simulatesSpeech {
            startSimulatedSpeech(pageId: pageId, notebookId: notebookId)
            return
        }
        #endif

        // Permissions — bail early with a descriptive error if either
        // is denied. Caller surfaces a system alert.
        #if DEBUG
        dlog("[Lecture] start phase=permissions")
        #endif
        try await ensureMicrophonePermission()
        await ensureSpeechPermission()       // optional — failure means no transcript

        self.pageId      = pageId
        self.notebookId  = notebookId
        self.recordId    = UUID()
        self.startedAt   = Date()

        #if DEBUG
        dlog("[Lecture] start phase=audioSession")
        #endif
        try await configureAudioSession()

        // New lecture writes land directly in the unified
        // `MediaStorage.lectures/` tree. The legacy notebook-scoped
        // `audio/lecture_<id>.m4a` location is read-only after Phase 3
        // — only used by the launch migration to find pre-existing
        // recordings. See `Documentation/MEDIA_SUBSYSTEM_AUDIT.md` §6.B.
        MediaStorage.ensureDirectoriesExist()
        let url = MediaStorage.url(for: .lectures, id: recordId)
        self.outputURL = url

        #if DEBUG
        dlog("[Lecture] start phase=engineAndFile")
        #endif
        try await startEngineAndFile(at: url)
        #if DEBUG
        dlog("[Lecture] start phase=speechRecognition")
        #endif
        await startSpeechRecognition()

        // Step 5: dropped the V5 draft-persistence pattern (no
        // SwiftData row exists until `stop()` returns a
        // `LectureRecorderResult` that `endLectureMode` commits as
        // an `AudioContent` + `PageElement`). The trade-off: a
        // mid-recording crash now loses the in-flight transcript.
        // Acceptable for v1 single-tester; can revisit if needed.

        startElapsedTimer()
        registerLifecycleObservers()

        isRecording = true
        isPaused    = false
    }

    #if DEBUG
    /// UI tests: ten minutes of speech in about a minute, with no
    /// microphone or speech model.
    nonisolated static var simulatesSpeech: Bool {
        ProcessInfo.processInfo.arguments.contains("-CNSimulatedSpeech")
    }

    private func startSimulatedSpeech(pageId: UUID, notebookId: UUID) {
        self.pageId = pageId
        self.notebookId = notebookId
        recordId = UUID()
        startedAt = Date()
        MediaStorage.ensureDirectoriesExist()
        let url = MediaStorage.url(for: .lectures, id: recordId)
        try? Data([0]).write(to: url)
        outputURL = url
        isRecording = true
        startElapsedTimer()
        Task { @MainActor [weak self] in
            var said = ""
            for word in 1...1500 {
                try? await Task.sleep(for: .milliseconds(40))
                guard let self, self.isRecording else { return }
                said += word % 12 == 0 ? "word\(word). " : "word\(word) "
                if word % 5 == 0 { self.ingestPartial(said) }
            }
        }
    }
    #endif

    func pause() {
        guard isRecording, !isPaused else { return }
        stopElapsedTimer()
        // `engine.pause()` is Core Audio IPC — same main-thread wedge
        // class as start/stop. Fire-and-forget off main; the UI state
        // flips immediately either way.
        if let eng = engine {
            Task.detached(priority: .userInitiated) { [eng] in
                eng.pause()
            }
        }
        Task { @MainActor in await self.endSpeechRecognition(commitFinal: true) }
        isPaused = true
    }

    func resume() {
        guard isRecording, isPaused, let eng = engine else { return }
        // `engine.start()` blocks on Core Audio IPC — detach it and
        // flip the UI state only once the engine actually restarted.
        Task { [weak self, eng] in
            let started = await Task.detached(priority: .userInitiated) { [eng] () -> Bool in
                do { try eng.start(); return true } catch { return false }
            }.value
            guard let self else { return }
            if started {
                self.startElapsedTimer()
                self.isPaused = false
                await self.startSpeechRecognition()
            } else {
                // Best-effort. If the engine fails to restart, stop
                // the session entirely rather than leaving the UI in
                // a half-paused state — the user can tap Lecture
                // again to start fresh.
                _ = await self.stop()
            }
        }
    }

    /// Stop recording, flush the audio file, hand back a
    /// `LectureRecorderResult` for the editor to commit as a V6
    /// `AudioContent` + `PageElement`. Returns `nil` for the
    /// "no recording in flight" case (programmer error) and for
    /// sub-second misfires (cleaned up to avoid orphaned files).
    func stop() async -> LectureRecorderResult? {
        guard isRecording else { return nil }
        stopElapsedTimer()
        unregisterLifecycleObservers()

        if let o = engineConfigObserver {
            NotificationCenter.default.removeObserver(o)
            engineConfigObserver = nil
        }
        // Tap removal, engine stop, and session deactivation are all
        // blocking Core Audio IPC — the same wedge class as the
        // config-change restart. Stop is the user's escape hatch
        // when a session goes bad, so it must never wedge the main
        // thread itself. Detach; `await` keeps the teardown ordering.
        if let eng = engine {
            await Task.detached(priority: .userInitiated) { [eng] in
                eng.inputNode.removeTap(onBus: 0)
                eng.stop()
            }.value
        }
        await endSpeechRecognition(commitFinal: true)

        await capture.setAudioFile(nil)
        engine = nil

        await Task.detached(priority: .userInitiated) {
#if os(iOS)
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
            }
#endif
        }.value

        let url = outputURL ?? URL(fileURLWithPath: "lecture_\(recordId.uuidString).m4a")
        let duration = elapsedSeconds
        guard duration >= 1.0 else {
            #if DEBUG
            dlog("[LectureRecorder] stop → discarding sub-second recording (duration=\(duration)s)")
            #endif
            try? FileManager.default.removeItem(at: url)
            isRecording = false
            isPaused    = false
            return nil
        }
        isRecording = false
        isPaused    = false

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTranscript = committedTranscript
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Step 5: kick off the post-recording refinement pass that
        // re-transcribes the saved M4A and writes a (usually richer)
        // transcript back into the V6 `AudioContent` row keyed by
        // `recordId`. The editor commits the initial row + transcript
        // synchronously from the return value below; refinement is
        // best-effort and fires-and-forgets.
        if FileManager.default.fileExists(atPath: url.path) {
            let refineRecordId = recordId
            let refineURL      = url
            Task.detached {
                await Self.refineTranscript(
                    contentId: refineRecordId,
                    audioURL:  refineURL
                )
            }
        }

        return LectureRecorderResult(
            recordId: recordId,
            audioURL: url,
            transcript: trimmedTranscript,
            durationSeconds: duration,
            title: trimmedTitle.isEmpty ? "Untitled lecture" : trimmedTitle
        )
    }

    // MARK: - Engine + file

    private func startEngineAndFile(at url: URL) async throws {
        let eng = AVAudioEngine()

        // The persistent `.m4a` is created lazily by
        // `AudioCaptureActor` from the format of the first captured
        // buffer — see `prepareFile`. The input hardware format can
        // shift between here and the first tap callback (the speech
        // AU forces the `.voiceChat` graph from 48 kHz down to
        // 24 kHz), so a file built up-front against the format read
        // now would reject every write once the tap re-installs
        // against the new rate.
        await capture.prepareFile(url: url)

        // `prepare()` pre-allocates the engine's internal buffers
        // before `start()` — mirrors the AudioRecorder fix that
        // resolved the "engine.start() succeeds but no buffers
        // flow" symptom. Cheap; safe to call on a freshly-allocated
        // engine.
        // Restart the engine whenever the audio graph reconfigures.
        // The notification fires on an arbitrary thread; hop to the
        // main actor before touching `self`.
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: eng,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.restartEngineAfterConfigChange()
            }
        }

        // Tap install + `prepare()` + `start()` all block on Core
        // Audio IPC (the tap path via `inputNode` / `inputFormat` /
        // `installTap`, the start path via the audio unit graph) and
        // are the second-most-common dictation wedge phase (after
        // `setActive(true)`) — see `Documentation/OPEN_ISSUES.md` §1.
        // Off-load the whole sequence to a detached task so the main
        // runloop stays responsive even when a graph call stalls.
        // Ordering preserved: tap installed before start.
        try await Task.detached(priority: .userInitiated) { [weak self, eng] in
            self?.installInputTap(on: eng.inputNode)
            eng.prepare()
            try eng.start()
        }.value
        #if DEBUG
        dlog("[Lecture] engine.start() OK, isRunning=\(eng.isRunning)")
        Task { [weak eng] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let eng else { return }
            dlog("[Lecture] engine.isRunning after 500ms = \(eng.isRunning)")
        }
        #endif
        engine = eng
    }

    /// Install the input tap, reading the input node's *current*
    /// output format at call time. The tap deep-copies each buffer
    /// off the engine queue and hands it to `AudioCaptureActor` for
    /// file write + speech-request append, and publishes an RMS
    /// level on the main actor.
    ///
    /// Factored out of `startEngineAndFile` so the configuration-
    /// change handler can re-install it against the post-change
    /// format — `installTap`'s `format:` is resolved once at install
    /// time, so a tap surviving a 48 kHz → 24 kHz hardware shift
    /// keeps the stale rate and makes `engine.start()` fail with
    /// `-10868` (`kAudioUnitErr_FormatNotSupported`).
    ///
    /// `nonisolated` — the config-change restart calls this from a
    /// detached task because `inputFormat(forBus:)` + `installTap`
    /// are blocking Core Audio IPC that must never run on the main
    /// actor. The body only touches the `capture` actor reference
    /// (a `let`), statics, and hops to the main actor explicitly
    /// for the level publish.
    nonisolated private func installInputTap(on input: AVAudioInputNode) {
        let captureActor = self.capture
        // Use the input node's *input* (hardware) format, NOT its
        // output format and NOT nil. When the speech AU forces a
        // `.voiceChat` graph the mic drops 48 kHz → 24 kHz; the engine's
        // input node then reports the new 24 kHz on `inputFormat` while
        // `outputFormat` (and therefore `format: nil`, which adopts the
        // output format) can still read the stale 48 kHz. Installing the
        // tap at 48 kHz against a 24 kHz hardware chain makes the engine
        // fail to initialise with `-10868` (and `installTap` itself can
        // throw) — the mic never starts, so dictation produces nothing.
        // `inputFormat(forBus:)` is the format the hardware actually
        // delivers, so the tap always matches the running graph.
        let format = input.inputFormat(forBus: 0)
        #if DEBUG
        dlog("[Lecture] installing tap — hw input format sr=\(format.sampleRate) ch=\(format.channelCount)")
        // Tap-fire counter mirroring AudioRecorder's diagnostic.
        // First call + every 50th thereafter print so we can confirm
        // the engine is actually delivering buffers. Resets per
        // install — acceptable for a debug counter.
        nonisolated(unsafe) var tapFireCount = 0
        #endif
        // A zero-rate / zero-channel format means the route is mid-
        // teardown; installing against it would throw. Skip — the next
        // config-change callback re-installs once the route settles.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            #if DEBUG
            dlog("[Lecture] installInputTap SKIP — hw format not ready (sr=\(format.sampleRate) ch=\(format.channelCount))")
            #endif
            return
        }
        // Level-meter throttle. The tap fires ~40–90×/s depending on
        // buffer size; publishing `audioLevel` (a @Published var) on
        // every buffer enqueues that many MainActor tasks per second
        // and invalidates every SwiftUI view observing the recorder.
        // The meter reads fine at ~10 Hz — publish every 5th buffer.
        nonisolated(unsafe) var levelPublishCounter = 0
        input.installTap(
            onBus:      0,
            bufferSize: Self.tapBufferSize,
            format:     format
        ) { [weak self] buffer, _ in
            #if DEBUG
            tapFireCount += 1
            if tapFireCount == 1 || tapFireCount % 50 == 0 {
                let frames = buffer.frameLength
                dlog("[Lecture] tap fired #\(tapFireCount), samples=\(frames)")
            }
            #endif
            levelPublishCounter += 1
            if levelPublishCounter % 5 == 0 {
                let rms = Self.rms(buffer: buffer)
                Task { @MainActor [weak self] in self?.audioLevel = rms }
            }

            // Copy off the AVAudioEngine queue. The actor will own
            // this copy; the engine is free to recycle the original.
            guard let copy = buffer.deepCopy() else { return }
#if os(macOS)
            let pcm = AudioPCMGain.boostedCopy(of: copy) ?? copy
#else
            let pcm = copy
#endif
            let wrapped = CapturedAudioBuffer(buffer: pcm)
            Task { await captureActor.handle(wrapped.buffer) }
        }
    }

    /// Re-start the engine after an `AVAudioEngineConfigurationChange`.
    /// The engine stops itself on a graph reconfiguration (most
    /// commonly when the speech recogniser's audio unit comes up).
    ///
    /// The reconfiguration can also change the input hardware format
    /// — the mic drops from 48 kHz to 24 kHz once the speech AU
    /// forces the `.voiceChat` graph down. The tap installed against
    /// the pre-change format then mismatches the new hardware format
    /// and `engine.start()` fails with `-10868`. Remove and
    /// re-install the tap against the current format before
    /// restarting; the persistent file is created lazily from the
    /// first buffer, so it follows the new format automatically.
    /// Re-entrancy guard: config changes can arrive in bursts while
    /// a restart is already in flight; a second synchronous restart
    /// would race the first inside Core Audio.
    private var isRestartingEngine = false

    private func restartEngineAfterConfigChange() {
        guard isRecording, !isPaused,
              let eng = engine, !eng.isRunning,
              !isRestartingEngine
        else { return }
        isRestartingEngine = true
        #if DEBUG
        dlog("[Lecture] config change — engine stopped, restarting (detached)")
        #endif
        // EVERY Core Audio call here must stay off the main actor:
        // not just `prepare()`/`start()` but also the `inputNode`
        // getter, `removeTap`, `inputFormat(forBus:)`, and
        // `installTap` — each is an IPC into mediaserverd that can
        // block indefinitely while the graph is mid-reconfiguration.
        // The first fix detached only prepare/start and the device
        // still froze: the log showed engine start OK, then main
        // wedged within 500 ms with no restart log — the tap
        // remove/re-install running synchronously on the main actor
        // was the remaining wedge. Device log signature: no
        // "config change" line (there was no entry log), no
        // "engine restarted", no "tap fired", and the 500 ms
        // isRunning debug check never printed.
        Task.detached(priority: .userInitiated) { [weak self, eng] in
            let input = eng.inputNode
            input.removeTap(onBus: 0)
            self?.installInputTap(on: input)
            eng.prepare()
            var started = false
            do {
                try eng.start()
                started = true
                #if DEBUG
                dlog("[Lecture] engine restarted after configuration change, isRunning=\(eng.isRunning)")
                #endif
            } catch {
                #if DEBUG
                dlog("[Lecture] engine restart after config change FAILED: \(error)")
                #endif
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isRestartingEngine = false
                // A further config change may have stopped the engine
                // again while this restart was in flight (its
                // notification was swallowed by the re-entrancy
                // guard). Re-run the check — but only after a
                // SUCCESSFUL start, so a persistently-failing engine
                // can't spin this into a hot retry loop.
                if started, let live = self.engine, !live.isRunning {
                    self.restartEngineAfterConfigChange()
                }
            }
        }
    }

    // MARK: - Speech recognition

    private func startSpeechRecognition() async {
        // Defensive teardown of any task that survived a prior
        // rotation — the recogniser refuses to host a second task
        // while a previous one still has a reference, and that's
        // the precise contention that drops the `handwritingd`
        // daemon connection.
        currentTask?.cancel()
        currentTask = nil
        await capture.endRequestAudio()

        #if DEBUG
        let authStatus = SFSpeechRecognizer.authorizationStatus()
        dlog("[Dictation] startSpeechRecognition — speech auth status=\(authStatus.rawValue) (\(authStatusString(authStatus)))")
        #endif

        // On-device only: the app promises that audio never leaves the
        // device, so without an on-device model the recording carries on
        // without a live transcript, and the user is told.
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recogniser = Self.makeOnDeviceRecogniser()
        else {
            self.recogniser = nil
            transcriptUnavailable = true
            #if DEBUG
            dlog("[Dictation] startSpeechRecognition — no permission or no on-device recogniser; recording without transcript")
            #endif
            return
        }
        self.recogniser = recogniser
        transcriptUnavailable = false
        #if DEBUG
        dlog("[Dictation] selected recogniser locale=\(recogniser.locale.identifier) supportsOnDevice=\(recogniser.supportsOnDeviceRecognition) isAvailable=\(recogniser.isAvailable)")
        #endif

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults  = true
        request.requiresOnDeviceRecognition = true
        request.taskHint                    = .dictation
        // Insert sentence punctuation (periods, commas, question marks)
        // into the transcription instead of one run-on string. iOS 16+.
        request.addsPunctuation             = true
        await capture.setRequest(request)

        #if DEBUG
        dlog("[Dictation] startSpeechRecognition — installing recognitionTask (onDevice=\(request.requiresOnDeviceRecognition))")
        #endif
        // Fresh task → fresh partial baseline. The first partial of a
        // new task is never a "reset" relative to the previous task's
        // last partial (rotation already folded that into committed).
        lastSessionPartial = ""
        taskStartedAt = Date()
        // `@Sendable` for the same reason as the refinement pass
        // below: `@preconcurrency import Speech` would otherwise let
        // this closure inherit @MainActor isolation while Speech may
        // deliver it on a private queue — a runtime isolation trap
        // in Release. The body only logs and hops to the main actor,
        // so nonisolated is correct.
        currentTask = recogniser.recognitionTask(with: request) { @Sendable [weak self] result, error in
            // Log BEFORE the Task hop so we can see whether iOS
            // is firing the callback at all. The hop is needed
            // because @MainActor isolation is required to touch
            // the @Published members on `self`, but the print
            // here doesn't need it.
            #if DEBUG
            dlog("[Dictation] recognitionTask callback fired — hasResult=\(result != nil) hasError=\(error != nil)")
            #endif
            // Extract plain values here: `SFSpeechRecognitionResult`
            // is not Sendable, so it must not cross into the
            // MainActor task.
            let partial = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal == true
            let hadError = error != nil
            #if DEBUG
            if let error {
                dlog("[Dictation] recogniser error: \(error)")
            }
            #endif
            Task { @MainActor [weak self] in
                guard let self else {
                    #if DEBUG
                    dlog("[Dictation] recognitionTask Task DROP — self gone")
                    #endif
                    return
                }
                if let partial {
                    self.ingestPartial(partial)
                    #if DEBUG
                    dlog("[Dictation] partial result, len=\(partial.count), isFinal=\(isFinal), preview=\(String(partial.prefix(40)))")
                    #endif
                }
                if hadError, self.lastSessionPartial.isEmpty,
                   Date().timeIntervalSince(self.taskStartedAt) < 1 {
                    // One failure can call back more than once.
                    if !self.isRotatingRecognition { self.quickFailures += 1 }
                } else {
                    self.quickFailures = 0
                }
                if isFinal || hadError {
                    await self.rotateRecognitionTaskIfStillRecording(
                        finalSegment: partial
                    )
                }
            }
        }
        #if DEBUG
        if currentTask == nil {
            dlog("[Dictation] recognitionTask install returned nil")
        }
        #endif
    }

    #if DEBUG
    private func authStatusString(_ status: SFSpeechRecognizerAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .denied:        return "denied"
        case .restricted:    return "restricted"
        case .authorized:    return "authorized"
        @unknown default:    return "unknown"
        }
    }
    #endif

    /// Called when a recognition task ends (timeout, final result,
    /// or error). If we're still recording AND not paused AND not
    /// backgrounded, commit the segment's final text and start a
    /// fresh request immediately.
    ///
    /// Strictly sequential: the previous task must be fully torn
    /// down before the new request is created, or the
    /// `handwritingd` daemon sees two competing sessions and
    /// invalidates both. `isRotatingRecognition` blocks re-entry
    /// from rapid-succession result callbacks. A 120ms delay
    /// between the old request's `endAudio()` and the new task's
    /// creation gives the daemon room to release the previous
    /// session — short enough that the user doesn't perceive a
    /// gap in the live transcript.
    /// Fold a freshly-delivered partial into `liveTranscript`,
    /// accumulating across in-session hypothesis resets.
    ///
    /// Normally a task's `bestTranscription` only grows or is revised
    /// in place, so `liveTranscript = committedTranscript + partial`.
    /// But after a pause the on-device recogniser can discard its prior
    /// context and restart the partial from scratch *within the same
    /// task* — the partial jumps from "…record an audio" to "Hi my name
    /// is…". Left alone that wipes the earlier sentence off the page
    /// (the "transcript disappears after a long pause" bug). We detect
    /// the reset — a shorter partial that no longer shares its opening
    /// word with the previous one — and promote the previous partial
    /// into `committedTranscript` first, so the new utterance appends
    /// rather than replaces.
    private func ingestPartial(_ partial: String) {
        // Empty/whitespace-only partial deliveries are transient
        // updates between hypothesis revisions — they are NOT the
        // recogniser dropping the user's words. The previous
        // behaviour set `liveTranscript = committed + ""` on every
        // empty partial, which during a pause produced the
        // "line erases then rewrites back" flash the moment the
        // next non-empty partial arrived. Bail without touching
        // any state so the last good transcript stays on screen.
        let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            #if DEBUG
            dlog("[Dictation] ingestPartial — dropping empty partial; preserving liveTranscript=\(liveTranscript.count) chars")
            #endif
            return
        }
        let now = Date()
        let silenceGap = now.timeIntervalSince(lastPartialArrivalAt)
        lastPartialArrivalAt = now

        if lastSessionPartial.isEmpty {
            // First partial of a fresh task (post-rotation) — the
            // rotation itself was usually triggered by silence, so
            // measure the same pause-paragraph rule here.
            if !committedTranscript.isEmpty {
                currentUtteranceSeparator =
                    silenceGap >= Self.paragraphPauseSeconds ? "\n" : " "
            }
        } else if isHypothesisReset(previous: lastSessionPartial,
                                    current: partial,
                                    silenceGap: silenceGap) {
            // The just-finished utterance folds into committed (with
            // ITS separator); the new one continues the sentence —
            // or opens a paragraph when a real pause preceded it.
            // A SINGLE newline starts a new paragraph; the rendered
            // paragraph style already adds a 10pt `paragraphSpacing`
            // gap, so `\n\n` (used previously) stacked a full empty
            // line ON TOP of that spacing — the "huge gap between
            // paragraphs" report.
            committedTranscript = Self.join(
                committedTranscript, lastSessionPartial,
                separator: currentUtteranceSeparator
            )
            currentUtteranceSeparator =
                silenceGap >= Self.paragraphPauseSeconds ? "\n" : " "
            #if DEBUG
            dlog("[Dictation] in-session hypothesis reset — folded \(lastSessionPartial.count)-char partial into committed (now \(committedTranscript.count) chars)")
            #endif
        }
        lastSessionPartial = partial
        liveTranscript = Self.join(
            committedTranscript, partial,
            separator: currentUtteranceSeparator
        )
    }

    /// Append `next` after `base`. Utterances continue the sentence
    /// (space); a long pause upgrades the break to a blank-line
    /// paragraph (see `paragraphPauseSeconds`). Empty `base` → just
    /// `next`.
    private static func join(
        _ base: String, _ next: String, separator: String = " "
    ) -> String {
        let b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let n = next.trimmingCharacters(in: .whitespacesAndNewlines)
        if b.isEmpty { return n }
        if n.isEmpty { return b }
        return b + separator + n
    }

    /// True when `current` is a fresh hypothesis (the recogniser
    /// restarted the sentence) rather than an in-place revision of
    /// `previous`.
    ///
    /// A revision keeps the same opening and usually grows
    /// ("I'm trying" → "I'm trying to record"). A reset diverges at the
    /// start — but the old first-word-only check missed two common
    /// cases that showed up as text being *replaced*:
    ///   • the new sentence starts with the same word ("The cat." →
    ///     "The dog…") — same first word, so it slipped through; and
    ///   • the new sentence is *longer* than the finished one.
    /// With `addsPunctuation` on, a partial that ends in sentence
    /// punctuation is a strong "this sentence is done" signal, so we
    /// treat a diverging opening after a finished sentence as a reset
    /// regardless of length. We compare a 12-character opening prefix
    /// (not just the first word) so same-first-word sentence changes
    /// are caught.
    private func isHypothesisReset(
        previous: String,
        current: String,
        silenceGap: TimeInterval
    ) -> Bool {
        guard !previous.isEmpty else { return false }
        let p = previous.lowercased()
        let c = current.lowercased()
        let prefixLen = min(12, min(p.count, c.count))
        guard prefixLen > 0, p.prefix(prefixLen) != c.prefix(prefixLen) else {
            return false
        }
        let trimmedPrev = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        let endsSentence = trimmedPrev.hasSuffix(".")
            || trimmedPrev.hasSuffix("!")
            || trimmedPrev.hasSuffix("?")
        // Diverging opening counts as a reset when the previous looks
        // finished (punctuation) OR the new partial is shorter (the
        // recogniser dropped its prior context) OR a real pause
        // preceded it. The pause test closes the hole the other two
        // left (device-log reproduced: "Hello" → pause → "Thank you"
        // — longer AND unpunctuated, so it was classed as a revision
        // and REPLACED the greeting on the page): a genuine first-
        // word revision arrives inside the recogniser's sub-second
        // callback train while speech is active; a diverging partial
        // that lands after the speaker audibly stopped is a new
        // utterance, and the old one must fold into committed.
        let pausedBeforeArrival = silenceGap >= Self.resetPauseSeconds
        return endsSentence
            || pausedBeforeArrival
            || current.count < previous.count
    }

    private func rotateRecognitionTaskIfStillRecording(finalSegment: String?) async {
        guard !isRotatingRecognition else { return }
        isRotatingRecognition = true
        defer { isRotatingRecognition = false }

        // Commit the final segment BEFORE tearing down the request
        // so the daemon's last delivered string is reflected in
        // `committedTranscript` regardless of what the new
        // session captures.
        if let finalSegment, !finalSegment.isEmpty {
            // A finished task = a finished utterance → its own line,
            // joined with the separator this utterance opened with.
            committedTranscript = Self.join(
                committedTranscript, finalSegment,
                separator: currentUtteranceSeparator
            )
        } else if !liveTranscript.isEmpty {
            // The task ended WITHOUT a final result — a silence
            // timeout or a daemon error (`result == nil`). Its
            // in-flight words were only ever delivered as
            // `isFinal == false` partials, so `finalSegment` is nil
            // and the branch above can't see them. `liveTranscript`
            // already holds `committedTranscript + " " + lastPartial`
            // (set on every partial callback), so promote the whole
            // thing to `committedTranscript`. Without this the next
            // session starts from a stale `committedTranscript` and
            // the transcript visibly resets — the 25→9 character
            // drop seen in the device dictation logs.
            committedTranscript = liveTranscript
                .trimmingCharacters(in: .whitespacesAndNewlines)
            #if DEBUG
            dlog("[Dictation] rotation without final result — promoted \(committedTranscript.count)-char liveTranscript to committed (partial would otherwise be lost)")
            #endif
        }
        // End the previous request's audio and finish the task.
        // `finish()` is preferred over `cancel()` here — it lets
        // any pending result deliver normally. The task's
        // completion handler clears the local reference; we
        // additionally nil it here to be safe.
        await capture.endRequestAudio()
        currentTask?.finish()
        currentTask = nil
        // Give the speech daemon a beat to release the previous
        // session before we ask for a new one. Without this delay
        // the new request often fails to connect with a daemon
        // invalidation error.
        try? await Task.sleep(for: .milliseconds(120))

        guard isRecording, !isPaused else { return }
#if os(iOS)
        guard UIApplication.shared.applicationState != .background else { return }
#endif
        guard quickFailures < Self.maxQuickFailures else {
            transcriptUnavailable = true
            return
        }
        await startSpeechRecognition()
    }

    /// Tear down the current recognition task. When
    /// `commitFinal == true` and the task delivered partial-only
    /// output, we splice the partial in as if it had been final so
    /// the user's most recent words aren't lost.
    private func endSpeechRecognition(commitFinal: Bool) async {
        await capture.endRequestAudio()
        currentTask?.cancel()
        if commitFinal, !liveTranscript.isEmpty {
            committedTranscript = liveTranscript
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        currentTask = nil
    }

    /// The first recogniser that works on this device: the language
    /// chosen in Settings, then the system language, then US English.
    private static func makeOnDeviceRecogniser() -> SFSpeechRecognizer? {
        let chosen = UserDefaults.standard.string(forKey: "ceciliasnotes.transcription.locale") ?? ""
        let candidateLocales: [Locale] = {
            var locales: [Locale] = []
            if !chosen.isEmpty {
                locales.append(Locale(identifier: chosen))
            }
            locales.append(Locale.current)
            locales.append(Locale(identifier: "en-US"))
            return locales
        }()

        for locale in candidateLocales {
            if let r = SFSpeechRecognizer(locale: locale), r.supportsOnDeviceRecognition {
                return r
            }
        }
        return nil
    }

    // MARK: - Refinement pass

    /// One-shot transcription of the finalised `.m4a` after stop —
    /// catches any gap the live recogniser left behind (notably the
    /// backgrounded intervals where recognition can't run).
    /// Best-effort; writes back into the store under the same
    /// record id when complete. Detached so the calling view's
    /// dismiss animation isn't blocked.
    private static func refineTranscript(
        contentId: UUID,
        audioURL:  URL
    ) async {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let recogniser = makeOnDeviceRecogniser()
        else { return }

        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.shouldReportPartialResults  = false
        request.requiresOnDeviceRecognition = true
        request.taskHint                    = .dictation
        request.addsPunctuation             = true

        // `@Sendable` is load-bearing: under `@preconcurrency import
        // Speech` a plain closure formed here silently inherits this
        // class's @MainActor isolation, and Speech is free to invoke
        // it off-main — the same runtime isolation trap
        // (dispatch_assert_queue_fail → SIGTRAP) that shipped in the
        // audio tap closures of build 2.1(1). @Sendable forces the
        // closure nonisolated so there is nothing to assert.
        let final: String? = await withCheckedContinuation { continuation in
            let cont = SpeechResultOnce(continuation)
            recogniser.recognitionTask(with: request) { @Sendable result, error in
                guard let result, result.isFinal else {
                    if error != nil { cont.resume(returning: nil) }
                    return
                }
                cont.resume(returning: result.bestTranscription.formattedString)
            }
        }
        guard let final, !final.isEmpty else { return }

        await MainActor.run {
            // Step 5: write the refined transcript into the V6
            // `AudioContent` row keyed by `contentId`. The "prefer
            // longer transcript" rule is enforced inside
            // `AudioElementCommit.updateTranscript` is intentionally
            // unconditional here — by the time refinement completes
            // the live transcript has already been committed, and
            // the refined one is usually richer. If it's not, the
            // user keeps a less-good transcript briefly; trade-off
            // is acceptable for a best-effort pass.
            AudioElementCommit.updateTranscript(
                contentId: contentId,
                transcript: final
            )
        }
    }

    // MARK: - Session + permissions

    /// Configure + activate the shared audio session off the main
    /// actor. `setActive(true)` is a blocking IPC into mediaserverd
    /// that can take seconds when CloudKit is mid-export holding the
    /// SQLite writer lock; running it on the main runloop wedged the
    /// entire app (see `Documentation/OPEN_ISSUES.md` §1). Detached
    /// to `userInitiated` so the wedge — if it still happens — only
    /// stalls a background task, and the dictation `withDictationTimeout`
    /// in `RecordingSession.startDictation` can recover the UI.
    private func configureAudioSession() async throws {
#if os(iOS)
        try await Task.detached(priority: .userInitiated) {
            let session = AVAudioSession.sharedInstance()
            // `.voiceChat` activates Apple's built-in noise-suppression
            // and echo-cancellation pipeline on the microphone input —
            // the closest equivalent to the spec's `.voiceRecording`
            // (which exists in iOS 18.4's docs but isn't surfaced as a
            // public `AVAudioSession.Mode` constant in the current
            // SDK). `.defaultToSpeaker` + `.allowBluetoothHFP` route
            // audio sensibly when no headphones are connected; HFP
            // replaces the deprecated `.allowBluetooth` option.
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetoothHFP]
            )
            try session.setActive(true)
        }.value
#endif
    }

    /// Microphone permission is delivered via a system callback that
    /// targets the main queue. When the main runloop is stalled by
    /// CloudKit's WAL checkpoint + Core Data import (the freeze
    /// pattern in `Documentation/OPEN_ISSUES.md` §1), the callback
    /// queues but never gets pulled — the `await` hangs indefinitely
    /// and the app appears frozen at the `[Lecture] start
    /// phase=permissions` marker. Running the request from a
    /// detached task lets the system callback resolve against a
    /// quiet background queue instead of fighting Core Data for
    /// the main runloop.
    private func ensureMicrophonePermission() async throws {
        let granted = await Task.detached(priority: .userInitiated) {
            await AVAudioApplication.requestRecordPermission()
        }.value
        guard granted else { throw LectureRecorderError.microphoneDenied }
    }

    /// Speech permission is optional — we can record audio without
    /// it; the transcript just stays empty. `SFSpeechRecognizer.requestAuthorization`
    /// delivers its callback on the main queue, same wedge as the
    /// microphone request above. Detached so the main runloop's
    /// state doesn't decide whether dictation can start.
    private func ensureSpeechPermission() async {
        _ = await Task.detached(priority: .userInitiated) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                SFSpeechRecognizer.requestAuthorization { _ in
                    cont.resume(returning: ())
                }
            }
        }.value
    }

    // MARK: - Timer

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        let anchor = Date()
        let alreadyElapsed = elapsedSeconds
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            // Compute the value in the Timer's run-loop context
            // before the Task hop so the result is a plain Sendable
            // `Double` crossing the actor boundary. The inner Task
            // re-captures `self` weakly via its own capture list so
            // the outer Timer closure's `weak var self` doesn't
            // bleed into concurrently-executing code — Swift 6
            // strict-concurrency rejects the implicit-var form.
            let elapsed = alreadyElapsed + Date().timeIntervalSince(anchor)
            Task { @MainActor [weak self] in
                self?.elapsedSeconds = elapsed
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    // MARK: - Background / foreground

    private func registerLifecycleObservers() {
#if os(iOS)
        let nc = NotificationCenter.default
        backgroundObserver = nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.endSpeechRecognition(commitFinal: true) }
        }
        foregroundObserver = nc.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording, !self.isPaused else { return }
                await self.startSpeechRecognition()
            }
        }
#endif
    }

    private func unregisterLifecycleObservers() {
        let nc = NotificationCenter.default
        if let b = backgroundObserver { nc.removeObserver(b) }
        if let f = foregroundObserver { nc.removeObserver(f) }
        backgroundObserver = nil
        foregroundObserver = nil
    }

    // MARK: - Helpers

    /// Convert an absolute URL in the Documents tree to a
    /// Documents-relative path so the `LectureRecord` doesn't pin
    /// to a sandbox-specific absolute string.
    private func relativePath(of url: URL) -> String {
        let docs = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0].path
        if url.path.hasPrefix(docs) {
            return String(url.path.dropFirst(docs.count).drop(while: { $0 == "/" }))
        }
        return url.lastPathComponent
    }

    nonisolated private static func rms(buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0] else { return 0 }
        let frameCount = vDSP_Length(buffer.frameLength)
        guard frameCount > 0 else { return 0 }
        var rms: Float = 0
        vDSP_rmsqv(data, 1, &rms, frameCount)
        return min(rms * 10, 1.0)
    }
}

// MARK: - Errors

enum LectureRecorderError: Error, LocalizedError {
    case microphoneDenied
    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Microphone access denied. Enable it in Settings."
        }
    }
}

// MARK: - AudioCaptureActor

/// Holds the live `AVAudioFile` and the active speech recognition
/// request on a non-isolated actor so the AVAudioEngine tap callback
/// — which runs on an internal queue, not the main actor — can read
/// and write those references without violating MainActor isolation.
/// Calls are serialised by the actor's executor, which preserves the
/// in-order semantics both the audio file writer and the speech
/// recogniser need.
///
/// `AVAudioFile` and `SFSpeechAudioBufferRecognitionRequest` are not
/// `Sendable` on the current SDK; the `@unchecked Sendable` wrappers
/// below carry them across the actor boundary. The contract is that
/// no other code holds a concurrent reference to either object while
/// the actor owns it, which the surrounding `LectureRecorder` flow
/// guarantees.
actor AudioCaptureActor {
    private var audioFile: AVAudioFile?
    private var pendingURL: URL?
    private var currentRequest: SFSpeechAudioBufferRecognitionRequest?

    /// Arm the actor to create the persistent `.m4a` lazily, from the
    /// format of the first captured buffer. Deferring creation until a
    /// real buffer arrives guarantees the file's sample rate and
    /// channel count match whatever the input hardware actually
    /// settled on — the engine's input format can shift (48 kHz →
    /// 24 kHz when the speech AU forces `.voiceChat` down) between
    /// engine setup and the first tap callback, and a file created
    /// up-front against the stale format rejects every write.
    func prepareFile(url: URL) {
        self.pendingURL = url
        self.audioFile = nil
    }

    func setAudioFile(_ file: AVAudioFile?) {
        self.audioFile = file
    }

    func setRequest(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        self.currentRequest = request
    }

    /// End the current request's audio and drop the reference. The
    /// recogniser will deliver one final result and then complete.
    func endRequestAudio() {
        currentRequest?.endAudio()
        currentRequest = nil
    }

    /// Append a captured PCM buffer to both the persistent audio file
    /// and (when present) the live recognition request. The buffer
    /// must be a deep copy of the engine's tap buffer — see
    /// `AVAudioPCMBuffer.deepCopy()`.
    func handle(_ buffer: AVAudioPCMBuffer) {
        // Lazily create the file from the first buffer's format so
        // the file always matches whatever rate the tap settled on.
        // Core Audio handles the PCM→AAC conversion automatically on
        // write; letting the encoder pick its own bit rate via
        // `AVEncoderAudioQualityKey` (rather than an explicit
        // `AVEncoderBitRateKey`) avoids `kAudioConverterEncodeBitRate`
        // rejections for unusual (sample rate, channel count) pairs.
        if audioFile == nil, let url = pendingURL {
            let settings: [String: Any] = [
                AVFormatIDKey:            Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey:          buffer.format.sampleRate,
                AVNumberOfChannelsKey:    Int(buffer.format.channelCount),
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            audioFile = try? AVAudioFile(forWriting: url, settings: settings)
            pendingURL = nil
        }
        try? audioFile?.write(from: buffer)
        currentRequest?.append(buffer)
    }
}

// MARK: - Sendable wrappers for Core Audio + Speech references

/// AVFoundation's PCM buffer is a reference type that the engine
/// recycles after the tap returns; we always pass a deep copy across
/// actor boundaries. The `@unchecked` declaration affirms that
/// promise to the compiler.
private nonisolated struct CapturedAudioBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}
