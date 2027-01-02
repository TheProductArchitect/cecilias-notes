import AVFoundation
import SwiftData
import XCTest
@testable import CeciliasNotesMac

/// Recordings play on the Mac, whenever their sound turns up.
@MainActor
final class MacAudioPlayerTests: XCTestCase {
    private var made: [UUID] = []

    override func tearDown() async throws {
        for id in made { try? FileManager.default.removeItem(at: MediaStorage.url(for: .audio, id: id)) }
        made = []
    }

    /// An AAC file like the recorder writes: a near-silent tone.
    private func sound(seconds: Double) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let frames = AVAudioFrameCount(seconds * 48_000)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = 0.001 * sin(Float(i) * 0.05) }
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            ])
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    private func clip(seconds: Double, data: Data?) -> AudioContent {
        MediaStorage.ensureDirectoriesExist()
        let content = AudioContent(durationSeconds: seconds, audioData: data)
        made.append(content.id)
        return content
    }

    private func wait(_ seconds: Double, until done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return done()
    }

    func test_playsAndMovesForward() async throws {
        let content = clip(seconds: 3, data: try sound(seconds: 3))
        let player = AudioPlaybackController()
        player.load(url: content.fileURL)
        player.togglePlayPause(content)
        let moved = await wait(5) { player.currentTime > 0.5 }
        XCTAssertTrue(moved, "stuck at \(player.currentTime)")
        player.pause()
    }

    func test_stopsAtTheEndAndPlaysAgain() async throws {
        let content = clip(seconds: 1, data: try sound(seconds: 1))
        let player = AudioPlaybackController()
        player.load(url: content.fileURL)
        player.togglePlayPause(content)
        let ended = await wait(5) { !player.isPlaying }
        XCTAssertTrue(ended, "still shows pause after the end")
        player.togglePlayPause(content)
        let moved = await wait(4) { player.currentTime > 0.2 && player.currentTime < 0.9 }
        XCTAssertTrue(moved, "did not play a second time")
        player.pause()
    }

    func test_soundArrivesAfterThePageOpened() async throws {
        let content = clip(seconds: 3, data: nil)
        let player = AudioPlaybackController()
        player.load(url: content.fileURL)
        content.audioData = try sound(seconds: 3)
        player.togglePlayPause(content)
        let moved = await wait(5) { player.currentTime > 0.5 }
        XCTAssertTrue(moved, "never picked the sound up")
        player.pause()
    }

    func test_fileStillBeingWrittenWhenThePageLoadedIt() async throws {
        let content = clip(seconds: 3, data: nil)
        let url = MediaStorage.url(for: .audio, id: content.id)
        let whole = try sound(seconds: 3)
        try whole.prefix(whole.count / 2).write(to: url)
        let player = AudioPlaybackController()
        player.load(url: content.fileURL)
        try? await Task.sleep(for: .seconds(1))
        try whole.write(to: url)
        player.togglePlayPause(content)
        let moved = await wait(5) { player.currentTime > 0.5 }
        XCTAssertTrue(moved, "never recovered from the unfinished file")
        player.pause()
    }

    func test_noSoundAtAll_doesNotPretendToPlay() async throws {
        let content = clip(seconds: 3, data: nil)
        let player = AudioPlaybackController()
        player.load(url: content.fileURL)
        player.togglePlayPause(content)
        try? await Task.sleep(for: .seconds(1))
        XCTAssertFalse(player.isPlaying)
    }
}
