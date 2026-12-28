import Foundation
import Testing
@testable import OpenMPTKit

private let sampleRate = 48_000
private let patternSeconds = 64 * 0.12  // speed 6, tempo 125

/// Three subsongs, each made of patterns with the same number as their order:
/// orders 0 and 1 go around, order 2 goes around by itself, and order 3 runs
/// off the end of the order list, which leads back to order 0.
private let songData = Fixtures.mod(
    orders: [0, 1, 2, 3], patternCount: 4,
    effects: [
        .init(pattern: 1, row: 63, command: 0xB, parameter: 0),
        .init(pattern: 2, row: 63, command: 0xB, parameter: 2),
    ]
)
private let looping = 1
private let jingle = 2

/// Drives the render-thread core without an audio device.
private final class Harness {
    let core: RealtimeCore
    let shared: PlayerShared
    private var framesRendered = 0
    private(set) var ordersHeard: Set<Int> = []
    private var left = [Float](repeating: 0, count: 480)
    private var right = [Float](repeating: 0, count: 480)

    init() throws {
        let module = try Module(data: songData)
        let loop = module.timeline()?.loopSection
        let renderer = Renderer(module: module, sampleRate: sampleRate)
        shared = PlayerShared(channels: renderer.numChannels, voicesPerSlot: 0, sampleRate: sampleRate, initialCapacity: 4096)
        core = RealtimeCore(renderer: renderer, shared: shared, loop: loop)
    }

    func select(_ subsong: Int) throws {
        let timeline = try #require(try Module(data: songData).timeline(subsong: subsong))
        shared.send(.selectSubsong(subsong, loop: timeline.loopSection, onlyEnd: timeline.onlyEnd))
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

    /// Seconds rendered until the song ended, or nil if it's still going
    /// after `limit`. Collects `ordersHeard` on the way.
    func secondsUntilEnd(limit: Double) -> Double? {
        let start = framesRendered
        ordersHeard = []
        while Double(framesRendered - start) / Double(sampleRate) < limit {
            callback()
            if state.hasEnded {
                return Double(framesRendered - start) / Double(sampleRate)
            }
            ordersHeard.insert(state.order)
        }
        return nil
    }

    var state: PlaybackState { shared.state(atHostTime: hostTime) }

    func drainEvents() -> [PlaybackEvent] {
        shared.events.withLock { queue in
            var events: [PlaybackEvent] = []
            while let event = queue.pop() { events.append(event.event) }
            return events
        }
    }

    private var hostTime: UInt64 { HostClock.ticks(seconds: 1 + Double(framesRendered) / Double(sampleRate)) }
}

/// One callback, plus the short tail libopenmpt adds when it stops a song.
private let tolerance = 0.3

// MARK: - Timelines

@Test func eachSubsongHasItsOwnTimeline() throws {
    let info = try ModuleInfo(data: songData)
    #expect(info.numSubsongs == 3)
    let timelines = try (0..<3).map { try #require(info.timeline(subsong: $0)) }

    #expect(timelines.map { Set($0.rows.map(\.order)) } == [[0, 1], [2], [3]])
    #expect(timelines.map { $0.rows.first?.pattern } == [0, 2, 3])
    #expect(timelines.allSatisfy { $0.rows.first?.startSeconds == 0 })
    #expect(abs(timelines[0].durationSeconds - 2 * patternSeconds) < 1e-6)
    #expect(abs(timelines[looping].durationSeconds - patternSeconds) < 1e-6)
    #expect(timelines[looping].loopStartIndex == 0)
    #expect(timelines[looping].isWrittenToLoop)
}

@Test func aSubsongThatRunsIntoAnotherEndsThere() throws {
    let timeline = try #require(try Module(data: songData).timeline(subsong: jingle))
    #expect(timeline.rows.count == 64)
    #expect(timeline.loopStartIndex == nil)
    #expect(!timeline.isWrittenToLoop)
    for looping in [Looping.once, .forever, .repeats(2, fadeOut: 8)] {
        #expect(timeline.durationSeconds(looping: looping) == timeline.durationSeconds)
    }
}

@Test(arguments: ["test.mod", "test.s3m", "test.xm", "test.mptm"])
func subsongTimelinesMatchLibopenmptsLengths(name: String) throws {
    let mod = try Module(url: Fixtures.vendoredModule(name))
    for subsong in 0..<mod.numSubsongs {
        let timeline = try #require(mod.timeline(subsong: subsong))
        mod.selectSubsong(subsong)
        #expect(timeline.durationSeconds == mod.durationSeconds)
        let first = try #require(timeline.rows.first)
        #expect(first.order == mod.currentOrder)
        // `patternForOrder` reads the selected subsong's order list.
        #expect(timeline.rows.allSatisfy { $0.pattern == mod.patternForOrder($0.order) })
    }
}

// MARK: - Playback

@Test func selectingASubsongStartsItFromTheTop() throws {
    let harness = try Harness()
    _ = harness.secondsUntilEnd(limit: 3)
    _ = harness.drainEvents()
    try harness.select(looping)
    harness.callback()

    #expect(harness.state.subsong == looping)
    #expect(harness.state.order == 2 && harness.state.row == 0)
    #expect(harness.state.positionSeconds < 0.1)
    #expect(harness.drainEvents() == [.subsongChanged(looping), .row(order: 2, pattern: 2, row: 0)])
}

@Test func selectingWhilePausedReportsTheChange() throws {
    let harness = try Harness()
    harness.shared.send(.stop)
    harness.callback()
    _ = harness.drainEvents()
    try harness.select(jingle)
    harness.callback()
    #expect(harness.drainEvents() == [.subsongChanged(jingle)])
    #expect(harness.state.order == 3)
    #expect(harness.state.isPaused)
}

@Test func aSubsongLoopsInPlace() throws {
    let harness = try Harness()
    harness.shared.send(.looping(.repeats(1, fadeOut: 2)))
    try harness.select(looping)
    let actual = try #require(harness.secondsUntilEnd(limit: 4 * patternSeconds))
    #expect(abs(actual - (2 * patternSeconds + 2)) < tolerance)
    #expect(harness.ordersHeard == [2])
}

@Test(arguments: [Looping.once, .forever, .repeats(1, fadeOut: 2)])
func aJinglePlaysOnce(looping: Looping) throws {
    let harness = try Harness()
    harness.shared.send(.looping(looping))
    try harness.select(jingle)
    let actual = try #require(harness.secondsUntilEnd(limit: 3 * patternSeconds))
    #expect(abs(actual - patternSeconds) < tolerance)
    #expect(harness.ordersHeard == [3])
}

@Test func aJingleStillEndsAfterSeeking() throws {
    let harness = try Harness()
    try harness.select(jingle)
    harness.shared.send(.seekSeconds(5))
    harness.callback()
    #expect(abs(harness.state.positionSeconds - 5) < 0.2)
    let rest = try #require(harness.secondsUntilEnd(limit: 3 * patternSeconds))
    #expect(abs(rest - (patternSeconds - 5)) < tolerance)
    #expect(harness.ordersHeard == [3])

    harness.shared.send(.seekSeconds(100))
    #expect(harness.secondsUntilEnd(limit: 0.1) != nil)

    harness.shared.send(.seekSeconds(0))
    let again = try #require(harness.secondsUntilEnd(limit: 3 * patternSeconds))
    #expect(abs(again - patternSeconds) < tolerance)
}

@Test func seekingToARowCountsFromTheSubsongsStart() throws {
    let harness = try Harness()
    try harness.select(looping)
    harness.shared.send(.seekOrderRow(order: 2, row: 32))
    harness.callback()
    #expect(abs(harness.state.positionSeconds - patternSeconds / 2) < 0.1)
}

@Test func goingBackToTheMainSongPlaysIt() throws {
    let harness = try Harness()
    try harness.select(jingle)
    #expect(harness.secondsUntilEnd(limit: 3 * patternSeconds) != nil)
    try harness.select(0)
    let actual = try #require(harness.secondsUntilEnd(limit: 4 * patternSeconds))
    #expect(abs(actual - 2 * patternSeconds) < tolerance)
    #expect(harness.ordersHeard == [0, 1])
}
