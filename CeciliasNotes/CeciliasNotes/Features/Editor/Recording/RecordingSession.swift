import AVFoundation
import Combine
import Foundation
import SwiftData
import SwiftUI
import UIKit

/// App-wide owner of "is there a recording happening?" state. Reads
/// flow through the singleton from three UI surfaces:
///   • `FloatingRecordingControls` (in-editor overlay).
///   • `RecordingPill` (app-root overlay, visible while the user is
///     elsewhere in the app).
///   • Inline `AudioElementView` strips during Voice Note recording.
///
/// Writes flow through `startVoiceNote(...)`, `startDictation(...)`,
/// and `stop()`. Both flows route to the same `AudioContent` data
/// model under the hood — the difference is UI surface + page side-
/// effects, not the schema.
///
/// Voice Note: inline audio strip pulses on the current page; no
/// new page, no transcript display, transcription happens silently
/// post-record (gated by Settings → autoTranscribe).
///
/// Dictation: a fresh page is created; transcript streams live into
/// a `TextContent` element on that page; overflow at sentence
/// boundaries creates continuation pages anchored back to the
/// recording via `TextContent.anchorAudioId`. On stop, the audio
/// strip is committed above the first transcript element (paired-
/// block layout per architecture §9).
@MainActor
final class RecordingSession: ObservableObject {

    static let shared = RecordingSession()

    @Published private(set) var state: State = .idle
    /// Elapsed time since the recording started, ticking at ~10 Hz.
    /// Lives on its own object on purpose: publishing it from the
    /// session re-rendered every view that observes the session ten
    /// times a second — including the editor toolbar, whose open
    /// "More" menu was rebuilt on every tick (main thread pinned,
    /// menu unusable while recording). Timer labels observe
    /// `clock` through `RecordingElapsedText`; nothing else does.
    let clock = RecordingClock()
    var elapsedSeconds: Double { clock.elapsedSeconds }
    /// One-shot banner content surfaced when a recording is cut
    /// short by an AVAudioSession interruption (phone call, Siri,
    /// etc.). Editor surfaces this through the existing media-error
    /// channel; cleared on next recording start.
    @Published var interruptionMessage: String?
    static let microphoneOffMessage = "Microphone access is off. Turn it on in Settings to record."

    // MARK: - State

    enum State: Equatable {
        case idle
        case voiceNote(VoiceNoteContext)
        case dictation(DictationContext)

        var isRecording: Bool {
            if case .idle = self { return false }
            return true
        }

        /// True only for a dictation session (drives the in-editor
        /// "summarise?" chip, which is meaningless for a plain voice
        /// note).
        var isDictation: Bool {
            if case .dictation = self { return true }
            return false
        }

        /// The notebook id the active recording belongs to, if any.
        /// Used by `RecordingPill` to navigate back to the right
        /// notebook when the user taps the pill from outside the
        /// editor.
        var notebookId: UUID? {
            switch self {
            case .idle: return nil
            case .voiceNote(let ctx): return ctx.notebookId
            case .dictation(let ctx): return ctx.notebookId
            }
        }

        /// The page id the active recording is currently writing to.
        /// For dictation, this tracks `currentPageId` — updated as
        /// the recorder rolls onto continuation pages — so tapping
        /// "return to recording" lands on the page the live
        /// transcript is actually appearing on, not just the
        /// notebook root.
        var pageId: UUID? {
            switch self {
            case .idle: return nil
            case .voiceNote(let ctx): return ctx.pageId
            case .dictation(let ctx): return ctx.currentPageId
            }
        }

        var startTime: Date? {
            switch self {
            case .idle: return nil
            case .voiceNote(let ctx): return ctx.startTime
            case .dictation(let ctx): return ctx.startTime
            }
        }
    }

    struct VoiceNoteContext: Equatable {
        let audioElementId: UUID      // PageElement.id of the inline pill
        let audioContentId: UUID      // AudioContent.id (matches m4a filename stem)
        let startTime: Date
        let pageId: UUID
        let notebookId: UUID
    }

    struct DictationContext: Equatable {
        let audioContentId: UUID      // AudioContent.id (matches m4a filename stem)
        /// PageElement.id of the inline pill created at START (shows
        /// the live "recording" strip); promoted to its final state
        /// on stop instead of creating a second pill.
        let audioElementId: UUID
        let originalPageId: UUID      // first dictation page — where the audio strip lands on stop
        var currentPageId: UUID       // updated as continuation pages are created
        let notebookId: UUID
        let startTime: Date
        /// First entry is the original page's TextContent; appends
        /// land as continuation pages are created. Used on stop to
        /// place the audio strip above the first element and to
        /// rewrite back-links if needed.
        var textElementIds: [UUID]
    }

    // MARK: - Recorders

    /// Owned by the session for the duration of an active recording;
    /// nil while `state == .idle`. Voice Note uses `AudioRecorder`
    /// (the simpler post-record transcription pipeline); Dictation
    /// uses `LectureRecorder` (live-streaming transcription via
    /// SFSpeechAudioBufferRecognitionRequest with rotation).
    private var audioRecorder: AudioRecorder?
    private var dictationRecorder: LectureRecorder?
    private var pendingRecordingURL: URL?
    private var isStopping = false

    /// Subscribers for `LectureRecorder.$liveTranscript` (Dictation
    /// only) and the elapsed-timer.
    private var cancellables: Set<AnyCancellable> = []
    private var elapsedTimer: Timer?
    private nonisolated(unsafe) var interruptionObserver: NSObjectProtocol?

    // MARK: - Init

    private init() {
        registerInterruptionObserver()
    }

    deinit {
        if let token = interruptionObserver {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Voice Note flow

    /// Start a Voice Note recording on the given page. Creates the
    /// inline audio PageElement immediately (in `.recording`
    /// rendering state — see `AudioElementView`) so the user sees
    /// the pulsing pill from the first frame. The audio file is
    /// written to `MediaStorage.url(for: .audio, id: audioContentId)`
    /// as the recorder runs; on stop, the element transitions to
    /// the standard play/pause/progress strip via
    /// `AudioElementCommit.finalizeVoiceNote(...)`.
    func startVoiceNote(
        on pageId: UUID,
        notebookId: UUID,
        pageSize: CGSize
    ) async {
        // Defense in depth — the mic button is hidden on read-only
        // devices, but a deep link or keyboard shortcut could still
        // route here. We refuse cleanly rather than half-start a
        // recording the UI can't surface.
        guard DeviceCapabilities.canRecord else { return }
        guard case .idle = state else { return }
        interruptionMessage = nil

        let recorder = AudioRecorder()
        // UI tests on a Mac without a microphone: enter the recording
        // state (strip, pill, clock) without opening the audio engine.
        #if DEBUG
        let simulatedMic = ProcessInfo.processInfo.arguments.contains("-CNSimulatedMic")
        #else
        let simulatedMic = false
        #endif

        let contentId = UUID()
        MediaStorage.ensureDirectoriesExist()
        let fileURL = MediaStorage.url(for: .audio, id: contentId)
        if !simulatedMic {
            do {
                try await recorder.requestPermission()
            } catch {
                interruptionMessage = Self.microphoneOffMessage
                return
            }
            do {
                try await recorder.start(outputURL: fileURL)
            } catch {
                interruptionMessage = "Couldn't start recording."
                return
            }
        }

        let elementId = AudioElementCommit.createRecordingPlaceholder(
            contentId: contentId,
            pageId: pageId,
            notebookId: notebookId,
            pageSize: pageSize
        )

        audioRecorder = recorder
        pendingRecordingURL = fileURL
        state = .voiceNote(VoiceNoteContext(
            audioElementId: elementId,
            audioContentId: contentId,
            startTime: Date(),
            pageId: pageId,
            notebookId: notebookId
        ))
        startElapsedTimer()
    }

    // MARK: - Dictation flow

    /// Start a Dictation recording. Inserts a fresh `Page` after
    /// the user's current page, navigates the editor to it (via
    /// the `pendingScrollPageIndex` hook on `EditorViewModel`),
    /// creates an initial `TextContent` element at the top of that
    /// new page, and starts the live-transcription recorder
    /// streaming text into it.
    ///
    /// `EditorViewModel` callbacks: `createPageAfterCurrent` and
    /// `selectPage` (provided as closures so this session stays
    /// view-model-agnostic and the same wire-up can be reused if
    /// the editor's API shape changes).
    func startDictation(
        notebookId: UUID,
        fromPageId: UUID,
        pageSize: CGSize,
        createNewPage: () -> Page?,
        navigateToPage: (UUID) -> Void
    ) async {
        // Read-only devices never start dictation — same defense
        // posture as `startVoiceNote`.
        guard DeviceCapabilities.canRecord else { return }
        #if DEBUG
        dlog("[Dictation] RecordingSession.startDictation entered, state=\(state)")
        #endif
        if case .idle = state {
            // Normal path — proceed.
        } else {
            // Defensive recovery: if a prior recording left the
            // state machine non-idle (a stop path failed half-way,
            // an interruption never re-armed the state, etc.),
            // hard-reset and retry once. Better than silently
            // refusing every subsequent dictation attempt for the
            // rest of the session.
            #if DEBUG
            dlog("[Dictation] state not idle (\(state)) — forcing resetSession() before retry")
            #endif
            resetSession()
            guard case .idle = state else {
                #if DEBUG
                dlog("[Dictation] ABORT — resetSession() did not land in .idle (state=\(state))")
                #endif
                return
            }
        }
        interruptionMessage = nil

        // Ask before adding the page, so a refusal leaves nothing behind.
        // Detached for the reason given in LectureRecorder.
        let micGranted = await Task.detached(priority: .userInitiated) {
            await AVAudioApplication.requestRecordPermission()
        }.value
        guard micGranted else {
            interruptionMessage = Self.microphoneOffMessage
            return
        }

        guard let newPage = createNewPage() else {
            #if DEBUG
            dlog("[Dictation] ABORT — createNewPage returned nil")
            #endif
            interruptionMessage = "Couldn't create a new page for dictation."
            return
        }
        #if DEBUG
        dlog("[Dictation] new page created id=\(newPage.id) number=\(newPage.pageNumber)")
        #endif

        let recorder = LectureRecorder()
        do {
            // Time-boxed start. AVAudioEngine init + AVAudioSession
            // activation have been observed to wedge indefinitely
            // when CloudKit is mid-export (the device log preceding
            // the freeze shows hundreds of `CoreData: WAL checkpoint`
            // entries hammering the SQLite writer lock). Without a
            // bound, the entire app freezes and the only escape is
            // a force-quit + reinstall. 8 seconds is generous for a
            // healthy device — anything longer is a wedge and the
            // user should see a recoverable error instead.
            // Capture the primitive IDs locally so the @Sendable
            // closure doesn't have to ferry a SwiftData @Model
            // instance across an actor boundary.
            let newPageId = newPage.id
            let nbId = notebookId
            try await withDictationTimeout(seconds: 8) {
                try await recorder.start(pageId: newPageId, notebookId: nbId)
            }
            #if DEBUG
            dlog("[Dictation] LectureRecorder.start succeeded")
            #endif
        } catch let error as DictationTimeoutError {
            #if DEBUG
            dlog("[Dictation] ABORT — recorder.start timed out: \(error)")
            #endif
            interruptionMessage = "Dictation took too long to start. Tap the dictation button again in a moment — iCloud may be syncing in the background."
            // Best-effort: tear the half-initialised recorder down
            // so the next attempt starts from a clean state.
            Task { _ = await recorder.stop() }
            return
        } catch {
            #if DEBUG
            dlog("[Dictation] ABORT — LectureRecorder.start threw: \(error)")
            #endif
            interruptionMessage = "Couldn't start dictation."
            return
        }

        recorder.$transcriptUnavailable
            .filter { $0 }
            .sink { [weak self] _ in
                self?.interruptionMessage = LectureRecorder.transcriptUnavailableMessage
            }
            .store(in: &cancellables)

        // Create the initial transcript text element at the top of
        // the new page. The element starts empty; the recorder's
        // `@Published liveTranscript` streams text in via the
        // sink below.
        let firstTextId = DictationFlowCommit.createInitialTextElement(
            pageId: newPage.id,
            notebookId: notebookId,
            pageSize: pageSize
        )
        #if DEBUG
        dlog("[Dictation] initial text element id=\(firstTextId)")
        #endif

        let contentId = UUID()
        // Live recording pill above the transcript, created NOW so the
        // user sees the recording is running (pulsing dot + timer) —
        // promoted to its ready state on stop, not re-created.
        let audioElementId = DictationFlowCommit.createRecordingPill(
            pageId: newPage.id,
            notebookId: notebookId,
            pageSize: pageSize,
            contentId: contentId
        )
        dictationRecorder = recorder
        #if DEBUG
        dlog("[Dictation] post-start phase=assignRecorder audioElement=\(audioElementId)")
        #endif
        state = .dictation(DictationContext(
            audioContentId: contentId,
            audioElementId: audioElementId,
            originalPageId: newPage.id,
            currentPageId: newPage.id,
            notebookId: notebookId,
            startTime: Date(),
            textElementIds: [firstTextId]
        ))
        #if DEBUG
        dlog("[Dictation] post-start phase=assignState")
        #endif

        navigateToPage(newPage.id)
        #if DEBUG
        dlog("[Dictation] post-start phase=navigatedToPage")
        #endif
        startElapsedTimer()
        #if DEBUG
        dlog("[Dictation] post-start phase=startedTimer")
        #endif
        subscribeLiveTranscript(recorder)
        #if DEBUG
        dlog("[Dictation] startDictation completed successfully, state=\(state)")
        #endif
    }

    private func subscribeLiveTranscript(_ recorder: LectureRecorder) {
        #if DEBUG
        dlog("[Dictation] subscribeLiveTranscript phase=enter")
        #endif
        recorder.$liveTranscript
            // Drop the initial "" emission so we don't spam an
            // empty `updateText` to SwiftData before the recogniser
            // has produced any real partial. The previous wiring
            // logged `routing 0 chars` on every dictation start —
            // harmless but noisy, and obscured whether real
            // partials were arriving.
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] transcript in
                self?.handleLiveTranscript(transcript)
            }
            .store(in: &cancellables)
        #if DEBUG
        dlog("[Dictation] subscribeLiveTranscript phase=stored")
        #endif
    }

    /// Stream the live transcript into the active dictation's
    /// current TextContent. Heuristic overflow check: when the
    /// running transcript on the current page exceeds
    /// `charsPerPage`, find the last sentence boundary within
    /// the buffer and split — earlier portion stays on the
    /// current TextContent, remainder seeds a new TextContent on
    /// a new page.
    private func handleLiveTranscript(_ transcript: String) {
        guard case .dictation(var ctx) = state else {
            #if DEBUG
            dlog("[Dictation] handleLiveTranscript dropped — state not dictation (\(state))")
            #endif
            return
        }
        guard let currentTextId = ctx.textElementIds.last else {
            #if DEBUG
            dlog("[Dictation] handleLiveTranscript dropped — no current text element id")
            #endif
            return
        }

        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        #if DEBUG
        dlog("[Dictation] handleLiveTranscript routing \(trimmed.count) chars → textElement=\(currentTextId)")
        #endif
        DictationFlowCommit.updateText(elementId: currentTextId, text: trimmed)

        // Approximate overflow: bytes-per-page heuristic at body
        // text size on a typical iPad page. Cheap; the architecture
        // doc acknowledges this as a v1 trade-off in §9. Real
        // TextKit measurement is a follow-up if users hit it.
        let charsPerPage = 1200
        guard trimmed.count > charsPerPage else { return }

        guard let split = sentenceBoundarySplit(trimmed, before: charsPerPage)
        else { return }

        // Commit the head text to the current element, then create
        // a new page + TextContent for the remainder. Update state
        // before the recorder writes more so subsequent
        // `handleLiveTranscript` calls land on the new element.
        DictationFlowCommit.updateText(elementId: currentTextId, text: split.head)
        guard let next = DictationFlowCommit.createContinuationPage(
            afterPageId: ctx.currentPageId,
            notebookId: ctx.notebookId,
            anchorAudioId: ctx.audioContentId,
            initialText: split.tail
        ) else { return }

        ctx.currentPageId = next.pageId
        ctx.textElementIds.append(next.textElementId)
        state = .dictation(ctx)

        // Sentence-boundary split was destructive on the recorder's
        // live transcript — we no longer need history past the
        // tail. `LectureRecorder.committedTranscript` keeps the
        // full transcript internally so the final m4a-level
        // refinement still has the entire text.
        dictationRecorder?.liveTranscript = split.tail
    }

    /// Split `text` at the last sentence boundary before `cutoff`.
    /// If no sentence-ending punctuation is found within the window,
    /// hard-break at `cutoff` rather than block continuation.
    private func sentenceBoundarySplit(
        _ text: String,
        before cutoff: Int
    ) -> (head: String, tail: String)? {
        let bounded = text.prefix(cutoff)
        let pattern = "[.!?]\\s+"
        let range = bounded.range(
            of: pattern,
            options: [.regularExpression, .backwards]
        )
        if let range {
            // Include the punctuation in the head; tail starts at
            // the first non-whitespace character after.
            let head = String(text[..<range.upperBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = String(text[range.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !head.isEmpty else { return nil }
            return (head, tail)
        }
        // No sentence boundary — hard break at cutoff.
        let head = String(text.prefix(cutoff))
        let tail = String(text.dropFirst(cutoff))
        return (head, tail)
    }

    // MARK: - Stop

    /// Finalize whichever recording is active. Voice Note: the
    /// inline placeholder transitions to its ready state; the
    /// audio file is sealed. Dictation: AudioContent is committed
    /// with the full transcript + audio strip element placed above
    /// the first transcript text element (paired-block layout).
    func stop() async {
        // A second Stop tap while the first is still tearing down
        // must not run the finalize path twice.
        guard !isStopping else { return }
        isStopping = true
        defer { isStopping = false }
        switch state {
        case .idle:
            return
        case .voiceNote(let ctx):
            await stopVoiceNote(ctx)
        case .dictation(let ctx):
            await stopDictation(ctx)
        }
    }

    /// Safety valve against a wedged session bricking the editor.
    /// The `.recordingPanel` interaction lock (which makes the canvas
    /// non-interactive) is held for as long as `state.isRecording`.
    /// If a prior teardown left `state` non-idle but both recorders
    /// gone — a dead wedge, not a live recording — drawing would stay
    /// disabled forever. Reset to `.idle` so the lock releases. A
    /// genuinely live recording (a recorder is present) is untouched.
    /// Safe to call on every editor open.
    func abandonIfWedged() {
        guard state.isRecording else { return }
        guard audioRecorder == nil, dictationRecorder == nil else { return }
        #if DEBUG
        dlog("[Recording] abandonIfWedged — state non-idle with no live recorder; resetting to idle")
        #endif
        resetSession()
    }

    private func stopVoiceNote(_ ctx: VoiceNoteContext) async {
        guard let recorder = audioRecorder else { resetSession(); return }
        let result: (duration: Double, fileSizeBytes: Int64)
        do {
            result = try await recorder.stop()
        } catch {
            resetSession()
            return
        }

        // Read both Settings toggles fresh at stop-time so changes
        // apply to the recording being stopped. These are the same
        // semantics the legacy EditorViewModel.stopRecording path
        // documented: save ON → audio strip (+ transcript when
        // transcription is on); save OFF + transcribe ON →
        // transcript-only text block, audio discarded; both OFF →
        // recording discarded outright. The pill flow previously
        // ignored "Save audio clips" entirely — the Settings toggle
        // was a no-op.
        let saveAudio = UserDefaults.standard
            .object(forKey: "ceciliasnotes.audio.saveClips") as? Bool ?? true
        let autoTranscribe = UserDefaults.standard
            .object(forKey: "ceciliasnotes.transcription.auto") as? Bool ?? true

        guard saveAudio || autoTranscribe else {
            // Nothing to keep. Retract the placeholder strip and
            // remove the temp audio.
            AudioElementCommit.discardRecordingPlaceholder(elementId: ctx.audioElementId)
            if let url = pendingRecordingURL {
                try? FileManager.default.removeItem(at: url)
            }
            resetSession()
            return
        }

        guard saveAudio else {
            AudioElementCommit.replaceWithTranscript(
                elementId: ctx.audioElementId,
                contentId: ctx.audioContentId,
                pageId: ctx.pageId,
                durationSeconds: result.duration)
            resetSession()
            return
        }

        AudioElementCommit.finalizeVoiceNote(
            elementId: ctx.audioElementId,
            contentId: ctx.audioContentId,
            durationSeconds: result.duration
        )

        // Post-record transcription, gated by the existing
        // `ceciliasnotes.transcription.auto` setting (architecture intent:
        // dictation always transcribes, voice notes are user-
        // configurable).
        if autoTranscribe, let url = pendingRecordingURL {
            let contentId = ctx.audioContentId
            Task.detached(priority: .utility) {
                await SpeechTranscriber.shared.transcribe(
                    url: url, annotationId: contentId
                )
            }
        }

        resetSession()
    }

    private func stopDictation(_ ctx: DictationContext) async {
        // The live recording pill was created at START — every exit
        // from this function must either promote it (finalize) or
        // discard it. A failure path that just resets the session
        // leaves a dead zero-duration strip on the page.
        guard let recorder = dictationRecorder else {
            AudioElementCommit.discardRecordingPlaceholder(elementId: ctx.audioElementId)
            resetSession()
            return
        }
        guard let result = await recorder.stop() else {
            AudioElementCommit.discardRecordingPlaceholder(elementId: ctx.audioElementId)
            resetSession()
            return
        }

        // Adopt the lecture file into the unified audio/ tree so
        // AudioContent.fileURL resolves; commit the strip above the
        // first text element on the original dictation page.
        let contentId = ctx.audioContentId
        let audioElementId = ctx.audioElementId
        let originalPageId = ctx.originalPageId
        let notebookId = ctx.notebookId
        let textElementIds = ctx.textElementIds
        let transcript = result.transcript
        let durationSeconds = result.durationSeconds
        let sourceURL = result.audioURL

        Task { @MainActor in
            let adopted = await MediaStorage.adoptAudio(at: sourceURL, id: contentId)
            guard adopted != nil else {
                // File-system move failed — the .m4a is gone; tell the
                // user rather than silently discarding the recording.
                // The start-created pill has no audio to promote to —
                // take it off the page with the rest of the teardown.
                AudioElementCommit.discardRecordingPlaceholder(elementId: audioElementId)
                self.interruptionMessage = "Recording couldn't be saved. Please check storage and try again."
                #if DEBUG
                dlog("[Dictation] stopDictation: adoptAudio returned nil — recording lost, sourceURL=\(sourceURL)")
                #endif
                return
            }
            DictationFlowCommit.finalizeDictation(
                audioElementId: audioElementId,
                contentId: contentId,
                originalPageId: originalPageId,
                notebookId: notebookId,
                textElementIds: textElementIds,
                transcript: transcript,
                durationSeconds: durationSeconds
            )

            // Meeting-assistant tail — same experience as the Mac:
            // first restructure the transcript in place (paragraphs,
            // topic headings, speaker labels — words verbatim; only
            // when it stayed in a single block), then distill the
            // summary above it. Both no-op quietly when Apple
            // Intelligence isn't available on this device.
            if let firstTextId = textElementIds.first {
                if textElementIds.count == 1,
                   let structured = await TranscriptStructurer.structureIfFaithful(transcript) {
                    DictationFlowCommit.updateText(elementId: firstTextId, text: structured)
                }
                MeetingSummaryCommit.generateIfWorthwhile(
                    transcript: transcript,
                    firstElementId: firstTextId,
                    notebookId: notebookId
                )
            }
        }

        resetSession()
    }

    private func resetSession() {
        stopElapsedTimer()
        cancellables.removeAll()
        audioRecorder = nil
        dictationRecorder = nil
        pendingRecordingURL = nil
        state = .idle
        clock.elapsedSeconds = 0
    }

    // MARK: - Elapsed timer

    private func startElapsedTimer() {
        stopElapsedTimer()
        let start = state.startTime ?? Date()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clock.elapsedSeconds = Date().timeIntervalSince(start)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    // MARK: - AVAudioSession interruption handling

    private func registerInterruptionObserver() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            guard let info = note.userInfo,
                  let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw)
            else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch type {
                case .began:
                    // Pause cleanly. v1 doesn't auto-resume — too
                    // many edge cases (call dropped, Siri returning
                    // mid-sentence) for the trade-off to be worth
                    // it on a single-tester build.
                    if self.state.isRecording {
                        self.interruptionMessage =
                            "Recording stopped due to interruption. Audio saved."
                        await self.stop()
                    }
                case .ended:
                    break
                @unknown default:
                    break
                }
            }
        }
    }
}

// MARK: - Recording clock

/// The 10 Hz elapsed-time tick, kept apart from `RecordingSession`
/// so only timer labels re-render with it.
@MainActor
final class RecordingClock: ObservableObject {
    @Published fileprivate(set) var elapsedSeconds: Double = 0
}

/// A timer label that follows the recording clock on its own,
/// without invalidating the view that hosts it.
struct RecordingElapsedText: View {
    @ObservedObject var clock: RecordingClock
    let format: (Double) -> String

    var body: some View {
        Text(format(clock.elapsedSeconds))
    }
}

// MARK: - Dictation timeout helper

/// Thrown when the time-boxed dictation start path exceeds its
/// budget. The caller surfaces a user-visible "try again in a
/// moment" message instead of letting the app sit on a wedged
/// audio engine.
struct DictationTimeoutError: Error {}

/// Race a throwing async operation against a timeout. Returns the
/// op's result if it finishes first, throws `DictationTimeoutError`
/// otherwise. The losing task is cancelled — but a wedged audio
/// engine doesn't honour cooperative cancellation, so the caller
/// must still tear down the partial state on the timeout branch
/// (see `RecordingSession.startDictation`).
@MainActor
private func withDictationTimeout<T: Sendable>(
    seconds: Double,
    op: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await op() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw DictationTimeoutError()
        }
        guard let result = try await group.next() else {
            throw DictationTimeoutError()
        }
        group.cancelAll()
        return result
    }
}
