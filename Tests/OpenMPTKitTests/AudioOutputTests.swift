#if canImport(AVFoundation)
import AVFoundation
import Foundation
import Testing
@testable import OpenMPTKit

@Test func sampleBuffersCarryInterleavedAudio() throws {
    let format = SampleBufferSink.format(sampleRate: 48_000)
    let audio = StereoAudio(left: [1, 2, 3], right: [-1, -2, -3])
    let time = CMTime(value: 4800, timescale: 48_000)
    let buffer = SampleBufferSink.sampleBuffer(audio, format: format, at: time)
    let bytes = Data(buffer.content)
    #expect(bytes == [Float(1), -1, 2, -2, 3, -3].withUnsafeBytes { Data($0) })
    #expect(buffer.presentationTimeStamp == time)
    #expect(buffer.duration.seconds == 3.0 / 48_000)
}

/// The real thing, silently.
@Test func playsPausesAndSeeks() async throws {
    let player = try Player(data: Fixtures.modData)
    let output = AudioOutput()
    output.volume = 0
    let events = player.events
    output.setPlayer(player)
    #expect(player.state.isPaused)
    player.resume()
    try await wait { player.state.positionSeconds > 0.5 }
    #expect(player.state.row >= 4)

    player.pause()
    try await wait { player.state.isPaused }
    let held = player.state.positionSeconds
    try await Task.sleep(for: .milliseconds(300))
    #expect(abs(player.state.positionSeconds - held) < 0.02)

    player.seek(order: 1, row: 60)
    player.resume()
    // The song ends 0.48 s later.
    let ended = Task {
        for await event in events where event == .ended { return true }
        return false
    }
    try await wait { player.state.hasEnded }
    #expect(player.state.hasEnded)
    #expect(await ended.value)
}

/// We queue only what the system asks for, so it has to ask for enough to ride
/// out a hold-up.
@Test func theSystemAsksForEnoughAudio() async throws {
    let player = try Player(data: Fixtures.modData)
    let output = AudioOutput()
    output.volume = 0
    output.setPlayer(player)
    player.resume()
    try await wait { player.state.positionSeconds > 1 }
    let frames = player.shared.output.withLock { $0.end } - player.shared.frame
    let seconds = Double(frames) / 48_000
    print("Seconds queued ahead: \(seconds)")
    #expect(seconds > 0.25)
}

/// Gives up after 10 seconds, so a failure doesn't hang the tests.
private func wait(until condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(condition())
}
#endif
