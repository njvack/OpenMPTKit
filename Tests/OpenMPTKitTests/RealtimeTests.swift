import Foundation
import Testing
@testable import OpenMPTKit

// Drives the render-thread core directly with synthetic host times, so the
// command queue, snapshot ring and latency lookup are tested without an
// audio device (and on Linux).

private struct Harness {
    let core: RealtimeCore
    let shared: PlayerShared
    let sampleRate = 48_000
    let ticksPerSecond = 1_000_000_000.0  // nanosecond host clock
    var hostTime: UInt64 = 1_000_000_000
    var left: [Float]
    var right: [Float]

    init(sliceFrames: Int = 256, bufferFrames: Int = 1024) throws {
        let renderer = Renderer(module: try Module(data: Fixtures.modData), sampleRate: 48_000)
        shared = PlayerShared(channels: renderer.numChannels, voicesPerSlot: renderer.numChannels + 16,
                              sampleRate: 48_000, sliceFrames: sliceFrames, initialCapacity: 256)
        core = RealtimeCore(renderer: renderer, shared: shared, sliceFrames: sliceFrames)
        left = Array(repeating: 0, count: bufferFrames)
        right = Array(repeating: 0, count: bufferFrames)
    }

    var ticksPerFrame: Double { ticksPerSecond / Double(sampleRate) }

    /// Render one callback's worth and advance host time.
    mutating func callback() {
        let frames = left.count
        let t = hostTime
        let core = self.core
        let tpf = ticksPerFrame
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                core.render(left: l.baseAddress!, right: r.baseAddress!, frames: frames, hostTime: t, ticksPerFrame: tpf)
            }
        }
        hostTime += UInt64(Double(frames) * tpf)
    }

    mutating func run(seconds: Double) {
        let n = Int(seconds * Double(sampleRate)) / left.count
        for _ in 0..<n { callback() }
    }
}

@Test func initialStateIsAvailableBeforeRendering() throws {
    let h = try Harness()
    let s = h.shared.state(atHostTime: 0)
    #expect(s.hostTime == 0)
    #expect(s.order == 0 && s.row == 0)
    #expect(s.channelVU.count == 4)
}

@Test func snapshotsAdvanceWithHostTime() throws {
    var h = try Harness()
    let start = h.hostTime
    h.run(seconds: 1.0)
    let early = h.shared.state(atHostTime: start + 10_000_000)  // +10 ms
    let late = h.shared.state(atHostTime: h.hostTime)
    #expect(late.positionSeconds > early.positionSeconds)
    #expect(late.row > early.row || late.order > early.order)
    #expect(late.hostTime <= h.hostTime)
}

@Test func lookupReturnsSliceGranularState() throws {
    var h = try Harness(sliceFrames: 128)
    h.callback()
    // Each 128-frame slice at 48 kHz is ~2.67 ms; a time inside the second
    // slice must resolve to the first slice's end-of-slice snapshot.
    let sliceTicks = UInt64(128 * h.ticksPerFrame)
    let t = h.hostTime - UInt64(1024 * h.ticksPerFrame) + sliceTicks + sliceTicks / 2
    let s = h.shared.state(atHostTime: t)
    #expect(s.hostTime == h.hostTime - UInt64(1024 * h.ticksPerFrame) + sliceTicks)
}

@Test func latencyShiftsAudibleState() throws {
    var h = try Harness()
    h.run(seconds: 0.5)
    let now = h.hostTime
    let noLatency = h.shared.state(atHostTime: now)
    h.shared.latencyTicks.store(200_000_000, ordering: .relaxed)  // 200 ms
    let withLatency = h.shared.state(atHostTime: now)
    #expect(withLatency.positionSeconds < noLatency.positionSeconds)
    #expect(withLatency.hostTime <= now)
}

@Test func seekCommandAppliesOnNextCallback() throws {
    var h = try Harness()
    h.run(seconds: 0.25)
    h.shared.send(.seekOrderRow(order: 1, row: 32))
    h.callback()
    let s = h.shared.state(atHostTime: h.hostTime)
    #expect(s.order == 1)
    #expect(s.row >= 32)
}

@Test func pauseOutputsSilenceAndHoldsPosition() throws {
    var h = try Harness()
    h.run(seconds: 0.25)
    h.shared.send(.paused(true))
    h.callback()
    let held = h.shared.state(atHostTime: h.hostTime)
    #expect(held.isPaused)
    #expect(h.left.allSatisfy { $0 == 0 } && h.right.allSatisfy { $0 == 0 })
    h.run(seconds: 0.25)
    #expect(h.shared.state(atHostTime: h.hostTime).positionSeconds == held.positionSeconds)

    h.shared.send(.paused(false))
    h.run(seconds: 0.1)
    let resumed = h.shared.state(atHostTime: h.hostTime)
    #expect(!resumed.isPaused)
    #expect(resumed.positionSeconds > held.positionSeconds)
}

@Test func endOfSongIsReportedAndOutputIsSilent() throws {
    var h = try Harness()
    let duration = h.core.renderer.module.durationSeconds
    h.shared.send(.seekSeconds(duration - 0.1))
    h.run(seconds: 0.5)
    #expect(h.shared.state(atHostTime: h.hostTime).hasEnded)
    #expect(h.left.allSatisfy { $0 == 0 })

    h.shared.send(.seekSeconds(0))
    h.callback()
    #expect(!h.shared.state(atHostTime: h.hostTime).hasEnded)
}

@Test func eventsStreamReportsRowsAndEnd() async throws {
    var h = try Harness()
    h.run(seconds: 0.5)
    let midSong = h.shared.state(atHostTime: h.hostTime)
    let duration = h.core.renderer.module.durationSeconds
    h.shared.send(.seekSeconds(duration - 0.1))
    let beforeEnd = h.hostTime
    h.run(seconds: 0.5)
    let afterEnd = h.hostTime

    // Feed the stream a clock that starts mid-song, then jumps past the end.
    let clock = Clock(beforeEnd - 1)
    var events: [PlaybackEvent] = []
    for await event in h.shared.events(pollInterval: .milliseconds(1), now: { clock.now }) {
        events.append(event)
        if events.count == 1 { clock.now = afterEnd }
        if event == .ended { break }
    }
    #expect(events.first == .row(order: midSong.order, pattern: midSong.pattern, row: midSong.row))
    #expect(events.last == .ended)
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64
    init(_ value: UInt64) { self.value = value }
    var now: UInt64 {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

@Test func commandQueueDropsWhenFull() {
    var q = CommandQueue(capacity: 2)
    let a = q.push(.paused(true))
    let b = q.push(.paused(false))
    let c = q.push(.repeatCount(1))
    #expect(a && b && !c)
    let out = UnsafeMutablePointer<Command>.allocate(capacity: 2)
    defer { out.deallocate() }
    let drained = q.drain(into: out)
    #expect(drained == 2)
    out.deinitialize(count: 2)
    let remaining = q.count
    #expect(remaining == 0)
}

@Test func historyCapacityFollowsLatency() {
    // 0 latency: one 4096-frame callback (16 slices) + 2 pad.
    #expect(PlayerShared.historyCapacity(latency: 0, sampleRate: 48_000, sliceFrames: 256) == 18)
    // 200 ms (Bluetooth-ish) at 48 kHz in 256-frame slices = 38 slices.
    #expect(PlayerShared.historyCapacity(latency: 0.2, sampleRate: 48_000, sliceFrames: 256) == 38 + 16 + 2)
    #expect(PlayerShared.stagingCapacity(sliceFrames: 256) == 32)
}

private func renderFor(_ core: RealtimeCore, callbacks: Int, start: UInt64, tpf: Double) -> UInt64 {
    var t = start
    var l = [Float](repeating: 0, count: 1024)
    var r = l
    for _ in 0..<callbacks {
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                core.render(left: lp.baseAddress!, right: rp.baseAddress!, frames: 1024, hostTime: t, ticksPerFrame: tpf)
            }
        }
        t += UInt64(1024 * tpf)
    }
    return t
}

@Test func settingLatencyResizesHistoryAndKeepsSnapshots() throws {
    let renderer = Renderer(module: try Module(data: Fixtures.modData), sampleRate: 48_000)
    let shared = PlayerShared(channels: 4, voicesPerSlot: 4, sampleRate: 48_000, sliceFrames: 256)
    let core = RealtimeCore(renderer: renderer, shared: shared, sliceFrames: 256,
                            stagingCapacity: PlayerShared.stagingCapacity(sliceFrames: 256))
    let tpf = 1e9 / 48_000.0
    #expect(shared.historyCapacity == 18)

    var t = renderFor(core, callbacks: 20, start: 1_000_000_000, tpf: tpf)
    let before = shared.state(atHostTime: t)

    shared.setLatency(reported: 0.2)  // e.g. AirPods
    #expect(shared.historyCapacity == 56)
    // Existing snapshots survive the resize.
    let after = shared.state(atHostTime: t + 200_000_000)
    #expect(after.positionSeconds == before.positionSeconds)

    // After enough playback, a 200 ms lookback resolves within one slice.
    t = renderFor(core, callbacks: 200, start: t, tpf: tpf)
    let s = shared.state(atHostTime: t)
    #expect(s.hostTime <= t && t - s.hostTime < UInt64(256 * tpf) + 1)

    // A negative user adjustment lowers the total and shrinks the ring.
    shared.setLatency(adjustment: -0.15)
    #expect(shared.historyCapacity == PlayerShared.historyCapacity(latency: 0.05, sampleRate: 48_000, sliceFrames: 256))
    #expect(shared.latencyTicks.load(ordering: .relaxed) == HostClock.ticks(seconds: 0.05))

    // Total latency never goes below zero.
    shared.setLatency(adjustment: -1)
    #expect(shared.latencyTicks.load(ordering: .relaxed) == 0)
}
