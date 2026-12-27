import Foundation
import Testing
@testable import OpenMPTKit

private let sampleRate = 48_000
private let patternSeconds = 64 * 0.12  // speed 6, tempo 125

/// An intro (order 0), then orders 1 and 2 going around.
private let loopingSong = Fixtures.mod(
    orders: [0, 1, 2], patternCount: 3,
    effects: [.init(pattern: 2, row: 63, command: 0xB, parameter: 1)]
)
/// Two patterns that run off the end of the order list.
private let endingSong = Fixtures.mod(orders: [0, 1], patternCount: 2)

private func timeline(_ data: Data) throws -> SongTimeline {
    try #require(try Module(data: data).timeline())
}

/// Drives the render-thread core without an audio device.
private final class Harness {
    let core: RealtimeCore
    let shared: PlayerShared
    private(set) var framesRendered = 0
    private(set) var left = [Float](repeating: 0, count: 1000)
    private var right = [Float](repeating: 0, count: 1000)

    init(_ data: Data, looping: Looping) throws {
        let module = try Module(data: data)
        let loop = module.timeline()?.loopSection
        let renderer = Renderer(module: module, sampleRate: sampleRate)
        shared = PlayerShared(channels: renderer.numChannels, voicesPerSlot: 0, sampleRate: sampleRate, initialCapacity: 4096)
        core = RealtimeCore(renderer: renderer, shared: shared, loop: loop)
        shared.send(.looping(looping))
    }

    func callback() {
        let time = hostTime
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                core.render(
                    left: l.baseAddress!, right: r.baseAddress!, frames: l.count,
                    hostTime: time, ticksPerFrame: HostClock.ticksPerSecond / Double(sampleRate)
                )
            }
        }
        framesRendered += left.count
    }

    /// Renders `seconds`, and returns the loudest sample.
    @discardableResult
    func run(seconds: Double) -> Float {
        var peak: Float = 0
        for _ in 0..<Int(seconds * Double(sampleRate)) / left.count {
            callback()
            peak = max(peak, left.map(abs).max() ?? 0)
        }
        return peak
    }

    /// Seconds rendered until the song ended, or nil if it's still going
    /// after `limit`.
    func secondsUntilEnd(limit: Double) -> Double? {
        let start = framesRendered
        while Double(framesRendered - start) / Double(sampleRate) < limit {
            callback()
            if state.hasEnded {
                return Double(framesRendered - start) / Double(sampleRate)
            }
        }
        return nil
    }

    var state: PlaybackState { shared.state(atHostTime: hostTime) }

    private var hostTime: UInt64 { HostClock.ticks(seconds: 1 + Double(framesRendered) / Double(sampleRate)) }
}

/// One callback, plus the short tail libopenmpt adds when it stops a song.
private let tolerance = 0.3

// MARK: - Length

@Test func lengthCountsRepeatsAndFade() throws {
    let timeline = try timeline(loopingSong)
    #expect(timeline.loopStartIndex == 64)
    let length = { try #require(timeline.durationSeconds(looping: $0)) }

    #expect(abs(try length(.once) - 3 * patternSeconds) < 1e-6)
    #expect(abs(try length(.repeats(2, fadeOut: 0)) - 7 * patternSeconds) < 1e-6)
    #expect(abs(try length(.repeats(1, fadeOut: 8)) - (5 * patternSeconds + 8)) < 1e-6)
    #expect(timeline.durationSeconds(looping: .forever) == nil)
}

@Test func timesInRepeatsFoldBackIntoTheFirstPass() throws {
    let timeline = try timeline(loopingSong)
    #expect(timeline.secondsInFirstPass(at: 1) == 1)
    let second = timeline.secondsInFirstPass(at: 3 * patternSeconds + 1)
    #expect(abs(second - (patternSeconds + 1)) < 1e-6)
    let tenth = timeline.secondsInFirstPass(at: (1 + 2 * 10) * patternSeconds + 1)
    #expect(abs(tenth - (patternSeconds + 1)) < 1e-6)
}

// MARK: - Which songs loop

@Test func jumpingBackIsWrittenToLoop() throws {
    #expect(try timeline(loopingSong).isWrittenToLoop)
    let toTheTop = Fixtures.mod(
        orders: [0], patternCount: 1,
        effects: [.init(pattern: 0, row: 63, command: 0xB, parameter: 0)]
    )
    #expect(try timeline(toTheTop).isWrittenToLoop)
}

@Test func runningOutOfOrdersIsNotWrittenToLoop() throws {
    #expect(try !timeline(endingSong).isWrittenToLoop)
    let jumpPastTheEnd = Fixtures.mod(
        orders: [0, 1], patternCount: 2,
        effects: [.init(pattern: 1, row: 63, command: 0xB, parameter: 0x7F)]
    )
    #expect(try !timeline(jumpPastTheEnd).isWrittenToLoop)
}

// MARK: - Playback

@Test(arguments: [
    Looping.once, .repeats(1, fadeOut: 0), .repeats(0, fadeOut: 3), .repeats(1, fadeOut: 8),
    // Longer than the loop, so it goes around again while fading.
    .repeats(1, fadeOut: 20),
])
func songEndsWhenItsLengthSays(looping: Looping) throws {
    let expected = try #require(try timeline(loopingSong).durationSeconds(looping: looping))
    let harness = try Harness(loopingSong, looping: looping)
    let actual = try #require(harness.secondsUntilEnd(limit: expected + 5))
    #expect(abs(actual - expected) < tolerance)
    harness.callback()
    #expect(harness.left.allSatisfy { $0 == 0 })
}

@Test func endingSongCanBeRepeatedToo() throws {
    let harness = try Harness(endingSong, looping: .repeats(1, fadeOut: 0))
    let actual = try #require(harness.secondsUntilEnd(limit: 6 * patternSeconds))
    #expect(abs(actual - 4 * patternSeconds) < tolerance)
}

@Test func foreverKeepsGoing() throws {
    let harness = try Harness(loopingSong, looping: .forever)
    #expect(harness.secondsUntilEnd(limit: 12 * patternSeconds) == nil)
}

@Test func fadeGetsQuieterAfterTheLastRepeat() throws {
    let harness = try Harness(loopingSong, looping: .repeats(0, fadeOut: 6))
    let full = harness.run(seconds: 3 * patternSeconds)
    let early = harness.run(seconds: 2)
    harness.run(seconds: 2)
    let late = harness.run(seconds: 1.9)
    #expect(full > 0)
    #expect(early > full / 2)
    #expect(late > 0)
    #expect(late < early / 4)
}

// MARK: - Seeking

@Test func seekingIntoARepeatLeavesTheRestToPlay() throws {
    let looping = Looping.repeats(2, fadeOut: 4)
    let length = try #require(try timeline(loopingSong).durationSeconds(looping: looping))
    let harness = try Harness(loopingSong, looping: looping)
    let target = 3 * patternSeconds + 2  // in the first repeat
    harness.shared.send(.seekSeconds(target))
    harness.callback()

    #expect(harness.state.order == 1)
    #expect(abs(harness.state.positionSeconds - target) < 0.2)
    let rest = try #require(harness.secondsUntilEnd(limit: length))
    #expect(abs(rest - (length - target)) < tolerance)
}

@Test func seekingIntoTheFadeIsAlreadyQuiet() throws {
    let harness = try Harness(loopingSong, looping: .repeats(0, fadeOut: 6))
    harness.shared.send(.seekSeconds(3 * patternSeconds + 5))
    let peak = harness.run(seconds: 0.5)
    let full = try Harness(loopingSong, looping: .once).run(seconds: 1)
    #expect(peak > 0)
    #expect(peak < full / 10)
    let rest = try #require(harness.secondsUntilEnd(limit: 3))
    #expect(abs(rest - 0.5) < tolerance)
}

@Test func seekingBackOutOfTheFadeRestoresTheRepeats() throws {
    let looping = Looping.repeats(1, fadeOut: 6)
    let length = try #require(try timeline(loopingSong).durationSeconds(looping: looping))
    let harness = try Harness(loopingSong, looping: looping)
    harness.shared.send(.seekSeconds(length - 1))
    harness.run(seconds: 0.5)
    harness.shared.send(.seekOrderRow(order: 0, row: 0))
    let actual = try #require(harness.secondsUntilEnd(limit: length + 5))
    #expect(abs(actual - length) < tolerance)
}

@Test func seekingPastTheEndStopsThere() throws {
    for looping in [Looping.repeats(1, fadeOut: 0), .repeats(1, fadeOut: 2)] {
        let harness = try Harness(loopingSong, looping: looping)
        harness.shared.send(.seekSeconds(1000))
        #expect(harness.secondsUntilEnd(limit: 1) != nil)
    }
}

// MARK: - Changing the setting while playing

@Test func turningForeverOffFadesAtTheNextLoopPoint() throws {
    let harness = try Harness(loopingSong, looping: .forever)
    harness.run(seconds: 6 * patternSeconds)  // halfway through the second repeat
    harness.shared.send(.looping(.repeats(0, fadeOut: 2)))
    let actual = try #require(harness.secondsUntilEnd(limit: 4 * patternSeconds))
    #expect(abs(actual - (patternSeconds + 2)) < tolerance)
}

@Test func choosingForeverDuringTheFadeCancelsIt() throws {
    let harness = try Harness(loopingSong, looping: .repeats(0, fadeOut: 4))
    harness.shared.send(.seekSeconds(3 * patternSeconds + 3))
    let faded = harness.run(seconds: 0.5)
    harness.shared.send(.looping(.forever))
    let restored = harness.run(seconds: 4)
    #expect(restored > faded * 4)
    #expect(!harness.state.hasEnded)
}
