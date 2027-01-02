import SwiftData
import SwiftUI
import UIKit

/// Renders one V6 `PageElement` of kind `.audio` as a compact play
/// strip per architecture §9: ~50pt tall, play/pause + elapsed-of-
/// total time label + thin progress bar.
///
/// Only the progress bar and the play button act on a touch of their
/// own; moving and deleting are `ElementHold`'s, as for every element.
/// The strip is always centred and 50pt tall.
struct AudioElementView: View {

    @Bindable var element: PageElement
    @Bindable var content: AudioContent
    let pageSize: CGSize

    static let stripHeight: CGFloat = 50

    var body: some View {
        let width = element.normalizedWidth * pageSize.width
        AudioElementStripContent(elementId: element.id, content: content) { ElementHold.delete(element) }
            .elementRotation(elementId: element.id, radians: element.rotation)
            .frame(width: width, height: Self.stripHeight)
            .position(
                x: max(0, (pageSize.width - width) / 2) + width / 2,
                y: element.normalizedY * pageSize.height + Self.stripHeight / 2
            )
            .frame(width: pageSize.width, height: pageSize.height, alignment: .topLeading)
    }
}

// MARK: - Playback strip (isolated from parent layout chrome)

/// Owns `AudioPlaybackController` + recording-session ticks so
/// 10 Hz `currentTime` updates don't invalidate the overlay shell.
private struct AudioElementStripContent: View {

    let elementId: UUID
    @Bindable var content: AudioContent
    let onDelete: () -> Void

    @Environment(\.theme) private var theme
    @StateObject private var player = AudioPlaybackController()
    @ObservedObject private var recordingSession = RecordingSession.shared
    @State private var seekDragSeconds: Double?

    private var isRecording: Bool {
        recordingSession.isRecording(into: elementId)
    }

    var body: some View {
        Group {
            if isRecording {
                recordingStrip
            } else {
                readyStrip
            }
        }
        .onAppear {
            #if DEBUG
            dlog("[AudioPlayback] AudioElementStripContent.onAppear — elementId=\(elementId.uuidString.prefix(8)) contentId=\(content.id.uuidString.prefix(8)) isRecording=\(isRecording)")
            #endif
            // Deferred one runloop tick: this onAppear fires INSIDE
            // the SwiftUI transaction that mounts the overlay tree
            // (scroll membership mounts pages mid-scroll). The
            // `isRecordingActive` binding write plus the @Published
            // mutations inside `player.load` were the "Publishing
            // changes from within view updates" warnings in the
            // device log — and the file stat + AVAudioPlayer prepare
            // were synchronous IO inside the mount transaction, paid
            // per page crossing while scrolling.
            let url = content.fileURL
            DispatchQueue.main.async {
                guard !isRecording else { return }
                #if DEBUG
                let fm = FileManager.default
                let exists = fm.fileExists(atPath: url.path)
                let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? -1
                let ubi = UbiquitousFileStatus.currentState(at: url)
                dlog("[AudioPlayback] file check — url=\(url.lastPathComponent) exists=\(exists) size=\(size) ubi=\(ubi) durationSecondsOnContent=\(content.durationSeconds)")
                #endif
                if case .downloading = UbiquitousFileStatus.currentState(at: url) {
                    _ = UbiquitousFileStatus.requestDownload(at: url)
                }
                player.load(url: url)
            }
        }
        .onDisappear { player.pause() }
        .onChange(of: isRecording) { _, nowRecording in
            guard !nowRecording else { return }
            player.load(url: content.resolvedFileURL() ?? content.fileURL)
        }
        .onReceive(NotificationCenter.default.publisher(for: .audioSeekRequested)) { note in
            guard let id   = note.userInfo?[AudioSeekKey.contentId] as? UUID,
                  let time = note.userInfo?[AudioSeekKey.time] as? Double,
                  id == content.id
            else { return }
            player.seek(to: time)
        }
    }

    private var readyStrip: some View {
        HStack(spacing: 10) {
            playPauseButton
            timeLabel
            progressTrack
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(theme.borderSubtle, lineWidth: 0.5)
                )
        )
        .contentShape(Rectangle())
        .onTapGesture { player.togglePlayPause(content) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(A11y.audioLabel(
            duration: content.durationSeconds,
            hasTranscription: !content.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ))
        .accessibilityHint(A11y.audioHint)
        .accessibilityAction(named: "Delete", onDelete)
    }

    private var recordingStrip: some View {
        HStack(spacing: 10) {
            RecordingPulseDot()
                .frame(width: 12, height: 12)
                .padding(.leading, 4)
            RecordingElapsedText(clock: recordingSession.clock, format: format)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.foreground)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button {
                Task { await RecordingSession.shared.stop() }
                HapticManager.shared.destructiveConfirmed()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(theme.accent))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop recording")
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.red.opacity(0.5), lineWidth: 1)
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recording in progress")
    }

    private var playPauseButton: some View {
        Button {
            player.togglePlayPause(content)
        } label: {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(theme.accent)
                .frame(width: 32, height: 32)
                .background(Circle().fill(theme.accentMuted))
                .padding(8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
    }

    private var timeLabel: some View {
        let totalDuration = player.duration > 0 ? player.duration : content.durationSeconds
        return Text(player.isMissing ? "still syncing" : "\(format(player.currentTime)) / \(format(totalDuration))")
            .font(.system(size: 11, weight: .regular, design: .monospaced))
            .foregroundStyle(theme.foregroundMuted)
            .lineLimit(1)
    }

    private var progressTrack: some View {
        GeometryReader { geo in
            let totalDuration = player.duration > 0 ? player.duration : max(content.durationSeconds, 0.01)
            let active = seekDragSeconds ?? player.currentTime
            let fraction = totalDuration > 0 ? min(1, max(0, active / totalDuration)) : 0

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(theme.borderSubtle)
                    .frame(height: 3)
                Capsule()
                    .fill(theme.accent)
                    .frame(width: geo.size.width * fraction, height: 3)
            }
            .frame(maxHeight: .infinity)
            .overlay(SeekSurface(
                moved: { seekDragSeconds = $0 * totalDuration },
                finished: { place in
                    seekDragSeconds = nil
                    if let place { player.seek(to: place * totalDuration) }
                }
            ))
        }
        .frame(maxHeight: .infinity)
    }

    private func format(_ seconds: Double) -> String { clockTime(seconds) }
}

/// Self-contained pulsing red dot. Used by the Voice Note inline
/// strip during recording — same metaphor as the floating
/// controls' dot.
struct RecordingPulseDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing: Bool = false
    var body: some View {
        Circle()
            .fill(Color.red)
            .scaleEffect(reduceMotion ? 1.0 : (pulsing ? 1.15 : 0.85))
            .animation(
                reduceMotion ? nil : .easeInOut(duration: 0.7).repeatForever(autoreverses: true),
                value: pulsing
            )
            .onAppear { if !reduceMotion { pulsing = true } }
            .onDisappear { pulsing = false }
    }
}
