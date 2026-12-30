import Foundation
import Synchronization
import Testing
@testable import OpenMPTKit

private let sampleRate = 48_000

/// Stands in for the system's player. Time only moves when the test says so.
private final class FakeSink: AudioSink {
    private final class Clock: PlaybackClock {
        let value = Atomic<Int64>(0)
        /// How far it moves each time someone looks.
        let step = Atomic<Int64>(0)
        var frame: Int64 { value.add(step.load(ordering: .relaxed), ordering: .relaxed).oldValue }
    }

    private let fakeClock = Clock()
    private(set) var isPlaying = false
    /// Left samples that are queued or were heard, by frame.
    private(set) var queued: [Int64: Float] = [:]
    var canFlushLater = true
    /// How much it wants queued.
    var seconds = 2.0
    var nextResult = EnqueueResult.queued
    private(set) var flushes = 0
    private(set) var resets = 0

    var clock: any PlaybackClock { fakeClock }
    var end: Int64 { (queued.keys.max() ?? -1) + 1 }

    func play() { isPlaying = true }
    func pause() { isPlaying = false }

    /// Instead of waiting, comes back as if there was a command.
    func enqueue(_ audio: StereoAudio, at frame: Int64) async -> EnqueueResult {
        guard Double(frame - clock.frame) < seconds * Double(sampleRate) else {
            return .interrupted
        }
        defer { nextResult = .queued }
        switch nextResult {
        case .queued, .interrupted:
            break
        case .lost:
            flush()
            return .lost
        case .failed:
            return .failed
        }
        for (offset, sample) in audio.left.enumerated() {
            queued[frame + Int64(offset)] = sample
        }
        return .queued
    }

    func wait(for duration: Duration) async -> Bool { false }

    func flush() {
        flushes += 1
        queued = queued.filter { $0.key < clock.frame }
    }

    func flush(from frame: Int64) async -> Bool {
        if canFlushLater {
            queued = queued.filter { $0.key < frame }
        }
        return canFlushLater
    }

    func reset() {
        resets += 1
        isPlaying = false
        queued = queued.filter { $0.key < clock.frame }
    }

    func advance(seconds: Double) {
        if isPlaying {
            fakeClock.value.add(Int64(seconds * Double(sampleRate)), ordering: .relaxed)
        }
    }

    /// Makes time pass while the feeder works, `frames` for each look at the
    /// clock.
    func run(frames: Int64) { fakeClock.step.store(frames, ordering: .relaxed) }

    /// Whether every frame up to `end` has audio.
    var hasNoGaps: Bool { (0..<end).allSatisfy { queued[$0] != nil } }

    func audio(_ range: Range<Int64>) -> [Float] { range.map { queued[$0] ?? .nan } }
}

private final class Harness {
    let sink = FakeSink()
    let feeder: Feeder
    let shared: PlayerShared

    init() async throws {
        let renderer = Renderer(module: try Module(data: Fixtures.modData), sampleRate: sampleRate)
        shared = PlayerShared(channels: renderer.numChannels, voicesPerSlot: 0, sampleRate: sampleRate)
        feeder = Feeder(sink: sink, sampleRate: sampleRate)
        feeder.setCore(RenderCore(renderer: renderer, shared: shared))
        await feeder.update()
    }

    func send(_ commands: Command...) async {
        commands.forEach(shared.send)
        await feeder.update()
    }

    func play(seconds: Double) async {
        for _ in 0..<Int((seconds / 0.25).rounded()) {
            sink.advance(seconds: 0.25)
            await feeder.update()
        }
    }

    var state: PlaybackState { shared.state(at: shared.frame) }
    /// Events heard since the last call, apart from rows.
    func events() -> [PlaybackEvent] {
        shared.takeEvents(upTo: shared.frame).filter {
            if case .row = $0 { false } else { true }
        }
    }
}

@Test func feederQueuesAheadButWaitsForResume() async throws {
    let h = try await Harness()
    #expect(!h.sink.isPlaying)
    #expect(h.state.isPaused)
    #expect(h.sink.end == 96_000)
    #expect(h.events() == [])

    await h.send(.paused(false))
    #expect(h.sink.isPlaying)
    await h.play(seconds: 3)
    #expect(h.sink.end >= 5 * 48_000 && h.sink.end < 5 * 48_000 + 4800)
    #expect(h.sink.hasNoGaps)
    #expect(h.events() == [.started])
    #expect(abs(h.state.positionSeconds - 3) < 0.001)
}

@Test func queuesAsMuchAsTheSinkWantsUpToALimit() async throws {
    let h = try await Harness()
    await h.send(.looping(.forever), .paused(false))
    h.sink.seconds = 10
    await h.play(seconds: 1)
    #expect(h.sink.end >= 11 * 48_000 && h.sink.end < 11 * 48_000 + 4800)
    h.sink.seconds = 600
    await h.play(seconds: 1)
    #expect(h.sink.end >= 32 * 48_000 && h.sink.end < 32 * 48_000 + 4800)

    // Nothing that is still to be heard was forgotten.
    var rows: [Int] = []
    for _ in 0..<240 {
        rows.append(h.state.row)
        #expect(h.shared.audio(at: h.shared.frame, frames: 100).left == h.sink.audio((h.shared.frame - 100)..<h.shared.frame))
        h.sink.advance(seconds: 0.12)
    }
    #expect(rows == (0..<240).map { (16 + $0) % 64 })
}

@Test func catchesUpWhileTheClockRuns() async throws {
    let h = try await Harness()
    await h.send(.looping(.forever), .paused(false))
    h.sink.advance(seconds: 5)
    h.sink.run(frames: 1)
    await h.feeder.update()
    h.sink.run(frames: 0)
    #expect(h.sink.end >= 7 * 48_000)
}

@Test func pausingHoldsThePositionAndKeepsTheQueue() async throws {
    let h = try await Harness()
    await h.send(.paused(false))
    await h.play(seconds: 1)
    let flushes = h.sink.flushes
    await h.send(.paused(true))
    #expect(!h.sink.isPlaying)
    #expect(h.state.isPaused)
    #expect(h.events() == [.started, .paused])  // not after the rows that are queued
    let held = h.state.positionSeconds
    await h.play(seconds: 1)
    #expect(h.state.positionSeconds == held)

    await h.send(.paused(false))
    await h.play(seconds: 1)
    #expect(h.events() == [.resumed])
    #expect(abs(h.state.positionSeconds - 2) < 0.001)
    #expect(h.sink.flushes == flushes)
}

@Test func seekingIsHeardRightAway() async throws {
    let h = try await Harness()
    await h.send(.paused(false))
    await h.play(seconds: 1)
    _ = h.events()
    await h.send(.seekOrderRow(order: 1, row: 32))
    #expect(h.state.order == 1 && h.state.row == 32)
    guard case .seeked(1, 32, _) = h.events().first else {
        Issue.record("expected .seeked")
        return
    }
    #expect(h.sink.isPlaying)
    await h.play(seconds: 0.25)
    #expect(h.state.order == 1 && h.state.row == 34)
    #expect(h.sink.hasNoGaps)
}

@Test func seekingWhilePausedStaysPaused() async throws {
    let h = try await Harness()
    await h.send(.seekOrderRow(order: 1, row: 0))
    #expect(!h.sink.isPlaying)
    #expect(h.state.order == 1)
    #expect(h.events().count == 1)
}

@Test func selectingASubsongWhilePausedIsReported() async throws {
    let h = try await Harness()
    await h.send(.selectSubsong(0, loop: nil, onlyEnd: nil))
    #expect(h.events() == [.subsongChanged(0)])
    #expect(h.state.isPaused)
}

@Test func stoppingGoesBackToTheStart() async throws {
    let h = try await Harness()
    await h.send(.paused(false))
    await h.play(seconds: 1)
    await h.send(.stop)
    #expect(h.state.isPaused && h.state.positionSeconds == 0)
    #expect(h.events() == [.started, .stopped])
    await h.send(.paused(false))
    await h.play(seconds: 0.25)
    #expect(h.events() == [.started])
}

/// Muting everything has to be heard from the next row, with what was queued
/// before that left alone, whether or not the system can take audio back.
@Test(arguments: [true, false])
func soundChangesFromTheNextRow(canFlushLater: Bool) async throws {
    let h = try await Harness()
    h.sink.canFlushLater = canFlushLater
    await h.send(.paused(false))
    await h.play(seconds: 1)
    // The first row at least 0.1 s from now is row 10, at 1.2 s.
    let join: Int64 = 57_600
    let before = h.sink.audio(48_000..<join)
    #expect(before.contains { $0 != 0 })

    await h.send(.mutedChannels(ChannelMask([0, 1, 2, 3])))
    #expect(h.sink.isPlaying)
    #expect(h.sink.audio(48_000..<join) == before)
    // The volume ramps down.
    #expect(h.sink.audio((join + 1000)..<(join + 40_000)).allSatisfy { abs($0) < 1e-4 })
    #expect(h.sink.hasNoGaps)
    #expect(h.sink.end >= 3 * 48_000)

    // Every row is still heard once, in order.
    await h.play(seconds: 1)
    let rows = h.shared.takeEvents(upTo: h.shared.frame).compactMap { event in
        if case .row(_, _, let row) = event { row } else { nil }
    }
    #expect(rows == Array(0...16))
}

@Test func endingIsHeardAfterTheLastRow() async throws {
    let h = try await Harness()
    await h.send(.seekOrderRow(order: 1, row: 60), .paused(false))  // 0.48 s left
    #expect(!h.events().contains(.ended))  // though it's rendered
    await h.play(seconds: 1)
    #expect(h.events().last == .ended)
    #expect(h.state.hasEnded)
}

@Test func loopingCanStillBeTurnedOnWhenTheEndIsQueued() async throws {
    let h = try await Harness()
    await h.send(.seekOrderRow(order: 1, row: 55), .paused(false))  // 1.08 s left
    await h.send(.looping(.forever))
    await h.play(seconds: 2)
    #expect(!h.events().contains(.ended))
    #expect(!h.state.hasEnded)
    #expect(h.state.order == 0)
}

@Test func lostAudioIsQueuedAgain() async throws {
    let h = try await Harness()
    await h.send(.paused(false))
    await h.play(seconds: 1)
    let before = h.sink.audio(60_000..<90_000)
    h.sink.nextResult = .lost
    await h.play(seconds: 0.25)
    #expect(h.sink.audio(60_000..<90_000) == before)
    #expect(h.sink.isPlaying)
    #expect(h.sink.hasNoGaps)
}

@Test func failureStartsTheSinkOver() async throws {
    let h = try await Harness()
    await h.send(.paused(false))
    await h.play(seconds: 1)
    h.sink.nextResult = .failed
    await h.play(seconds: 0.25)
    #expect(h.sink.resets == 1)
    #expect(!h.sink.isPlaying)
    await h.feeder.update()
    #expect(h.sink.isPlaying)
    #expect(h.sink.hasNoGaps)
}

@Test func aNewPlayerReplacesTheOldOne() async throws {
    let h = try await Harness()
    await h.send(.paused(false))
    await h.play(seconds: 1)
    let renderer = Renderer(module: try Module(data: Fixtures.modData), sampleRate: sampleRate)
    let next = PlayerShared(channels: renderer.numChannels, voicesPerSlot: 0, sampleRate: sampleRate)
    h.feeder.setCore(RenderCore(renderer: renderer, shared: next))
    #expect(!h.sink.isPlaying)
    #expect(h.state.isPaused && abs(h.state.positionSeconds - 1) < 0.001)

    next.send(.paused(false))
    await h.feeder.update()
    await h.play(seconds: 0.5)
    #expect(abs(next.state(at: next.frame).positionSeconds - 0.5) < 0.001)
    #expect(h.sink.hasNoGaps)
}
