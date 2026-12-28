import Foundation
import Synchronization
import Testing
@testable import OpenMPTKit

// Drives the render-thread core directly with a synthetic host clock (in
// HostClock units: mach ticks on Apple, nanoseconds elsewhere), so tick splitting, snapshots, latency and events are tested without
// an audio device (and on Linux).

private let sampleRate = 48_000
private let tpf = HostClock.ticksPerSecond / Double(sampleRate)  // host ticks per frame
private func ms(_ m: Double) -> UInt64 { HostClock.ticks(seconds: m / 1000) }

private final class Harness {
    let core: RealtimeCore
    let shared: PlayerShared
    var hostTime: UInt64 = HostClock.ticks(seconds: 1)
    var left: [Float]
    var right: [Float]

    init(bufferFrames: Int = 512, initialCapacity: Int? = 4096) throws {
        let renderer = Renderer(module: try Module(data: Fixtures.modData), sampleRate: sampleRate)
        shared = PlayerShared(channels: renderer.numChannels, voicesPerSlot: renderer.numChannels + 16,
                              sampleRate: sampleRate, initialCapacity: initialCapacity)
        core = RealtimeCore(renderer: renderer, shared: shared)
        left = Array(repeating: 0, count: bufferFrames)
        right = Array(repeating: 0, count: bufferFrames)
    }

    /// Render one callback's worth and advance host time.
    func callback() {
        let frames = left.count
        let t = hostTime
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                core.render(left: l.baseAddress!, right: r.baseAddress!, frames: frames, hostTime: t, ticksPerFrame: tpf)
            }
        }
        hostTime += UInt64(Double(frames) * tpf)
    }

    func run(seconds: Double) {
        for _ in 0..<Int(seconds * Double(sampleRate)) / left.count { callback() }
    }

    func state(at t: UInt64? = nil) -> PlaybackState { shared.state(atHostTime: t ?? hostTime) }

    /// All events published so far, without timing.
    func drainEvents() -> [PlaybackEvent] {
        shared.events.withLock { q in
            var out: [PlaybackEvent] = []
            while let e = q.pop() { out.append(e.event) }
            return out
        }
    }
}

private let tickFrames = 960  // MOD default: speed 6, tempo 125 → 20 ms per tick

@Test func tickSplittingDoesNotChangeTheAudio() throws {
    // Render 3 s through the core (split at every tick boundary) and
    // straight through libopenmpt; the output must be bit-identical.
    let h = try Harness(bufferFrames: 700)  // odd size so callbacks straddle ticks
    let plain = try Module(data: Fixtures.modData)
    let n = 700
    var pl = [Float](repeating: 0, count: n), pr = pl
    for _ in 0..<(3 * sampleRate / n) {
        h.callback()
        _ = pl.withUnsafeMutableBufferPointer { l in
            pr.withUnsafeMutableBufferPointer { r in
                plain.renderStereo(sampleRate: Int32(sampleRate), frameCount: n, left: l.baseAddress!, right: r.baseAddress!)
            }
        }
        #expect(h.left == pl)
        #expect(h.right == pr)
    }
}

@Test func initialStateIsAvailableBeforeRendering() throws {
    let h = try Harness()
    let s = h.state(at: 0)
    #expect(s.order == 0 && s.row == 0)
    #expect(s.channelVU.count == 4)
}

@Test func oneSnapshotPerTick() throws {
    let h = try Harness()
    let start = h.hostTime
    h.run(seconds: 0.5)
    // Sample the middle of each of the first 20 ticks; tick numbers must
    // step 0,1,...,5,0,1,... and rows advance every 6 ticks.
    for k in 0..<20 {
        let mid = start + UInt64((Double(k * tickFrames) + Double(tickFrames) / 2) * tpf)
        let s = h.state(at: mid)
        #expect(s.tick == k % 6, "tick \(k)")
        #expect(s.row == k / 6, "tick \(k)")
        #expect(s.ticksPerRow == 6)
        #expect(abs(s.tickProgress - 0.5) < 0.01, "tick \(k)")
    }
}

@Test func playheadExtrapolatesWithinTick() throws {
    let h = try Harness()
    let start = h.hostTime
    h.run(seconds: 0.5)
    let t0 = start + UInt64(Double(5 * tickFrames + 10) * tpf)
    let a = h.state(at: t0)
    let b = h.state(at: t0 + ms(10))  // +10 ms, same tick
    #expect(a.tick == b.tick)
    #expect(abs((b.positionSeconds - a.positionSeconds) - 0.010) < 0.0005)
    #expect(b.tickProgress > a.tickProgress)
    // A voice's position moves by increment × frames.
    let va = a.voices[0], vb = b.voices[0]
    #expect(va.isActive)
    let expected = va.increment * 480
    let moved = (vb.position - va.position + Double(vb.loopEnd - vb.loopStart))
        .truncatingRemainder(dividingBy: Double(vb.loopEnd - vb.loopStart))
    #expect(abs(moved - expected.truncatingRemainder(dividingBy: Double(vb.loopEnd - vb.loopStart))) < 0.01)
}

@Test func latencyShiftsAudibleState() throws {
    let h = try Harness()
    h.run(seconds: 0.5)
    let now = h.hostTime
    let noLatency = h.state(at: now)
    h.shared.setLatency(reported: 0.2)
    let withLatency = h.state(at: now)
    #expect(abs((noLatency.positionSeconds - withLatency.positionSeconds) - 0.2) < 0.03)
}

@Test func seekAppliesOnNextCallbackAndIsReported() throws {
    let h = try Harness()
    h.run(seconds: 0.25)
    _ = h.drainEvents()
    h.shared.send(.seekOrderRow(order: 1, row: 32))
    h.callback()
    let s = h.state()
    #expect(s.order == 1)
    #expect(s.row >= 32)
    let events = h.drainEvents()
    guard case let .seeked(order, row, seconds)? = events.first else {
        Issue.record("expected .seeked first, got \(events)")
        return
    }
    #expect(order == 1 && row == 32)
    #expect(seconds > 0)
    #expect(events.contains(.row(order: 1, pattern: 0, row: 32)))
}

@Test func pauseResumeStopEvents() throws {
    let h = try Harness()
    h.run(seconds: 0.1)
    h.shared.send(.paused(true))
    h.callback()
    let held = h.state()
    #expect(held.isPaused)
    #expect(h.left.allSatisfy { $0 == 0 })
    h.run(seconds: 0.1)
    #expect(h.state().positionSeconds == held.positionSeconds)

    h.shared.send(.paused(false))
    h.run(seconds: 0.1)
    #expect(!h.state().isPaused)
    #expect(h.state().positionSeconds > held.positionSeconds)

    h.shared.send(.stop)
    h.callback()
    #expect(h.state().isPaused)
    #expect(h.state().positionSeconds == 0)
    h.shared.send(.paused(false))
    h.callback()

    let kinds = h.drainEvents().filter {
        if case .row = $0 { false } else { true }
    }
    #expect(kinds == [.started, .paused, .resumed, .stopped, .started])
}

@Test func everyRowIsReportedExactlyOnce() throws {
    // Play the whole fixture (2 orders × 64 rows) and check the row events.
    let h = try Harness(bufferFrames: 1024)
    h.run(seconds: 16)  // 128 rows × 120 ms = 15.36 s
    let events = h.drainEvents()
    let rows = events.compactMap { e -> [Int]? in
        if case let .row(o, _, r) = e { [o, r] } else { nil }
    }
    #expect(rows.count == 128, "\(rows.count) rows; first \(rows.prefix(3)), last \(rows.suffix(3)), events \(events.count)")
    #expect(rows == (0..<128).map { [$0 / 64, $0 % 64] })
    #expect(events.first == .started)
    #expect(events.last == .ended)
    #expect(h.state().hasEnded)
    #expect(h.core.droppedEvents == 0)
}

@Test func eventsAreDeliveredWhenAudible() async throws {
    let h = try Harness()
    h.shared.setLatency(reported: 0.1)
    let t0 = h.hostTime
    let clock = TestClock(t0)
    let received = Received()
    let shared = h.shared
    let stream = shared.subscribe()
    let pump = Task { await shared.runEventPump(now: { clock.now }, maxSleep: .milliseconds(1)) }
    let reader = Task { for await e in stream { received.append(e) } }
    defer { pump.cancel(); reader.cancel() }

    h.run(seconds: 0.2)  // renders .started, row 0 (at ~0 ms) and row 1 (at 120 ms)

    // Clock at render time 50 ms + 100 ms latency: only row 0 is audible.
    clock.now = t0 + ms(150)
    try await received.wait(forCount: 2)
    try await Task.sleep(for: .milliseconds(50))  // time for row 1 to arrive too early
    #expect(received.all == [.started, .row(order: 0, pattern: 0, row: 0)])

    // Row 1 (rendered at 120 ms) becomes audible at 220 ms.
    clock.now = t0 + ms(230)
    try await received.wait(forCount: 3)
    #expect(received.all == [.started, .row(order: 0, pattern: 0, row: 0), .row(order: 0, pattern: 0, row: 1)])
}

@Test func settingLatencyResizesHistoryAndKeepsSnapshots() throws {
    let h = try Harness(initialCapacity: nil)
    let zero = PlayerShared.historyCapacity(latency: 0, sampleRate: sampleRate)
    #expect(h.shared.historyCapacity == zero)
    h.run(seconds: 0.5)
    let before = h.state()

    h.shared.setLatency(reported: 0.2)  // e.g. AirPods
    #expect(h.shared.historyCapacity == PlayerShared.historyCapacity(latency: 0.2, sampleRate: sampleRate))
    // Snapshots survive the resize: looking 200 ms later lands on the same tick.
    let after = h.state(at: h.hostTime + ms(200))
    #expect(after.order == before.order && after.row == before.row && after.tick == before.tick)

    // After more playback, the audible state is 200 ms behind the newest.
    h.run(seconds: 1)
    let audible = h.state()
    h.shared.setLatency(reported: 0.2)  // unchanged; re-read
    #expect(audible.positionSeconds > 1.2 && audible.positionSeconds < 1.35)

    // Adjustment lowers the total; total never goes below zero.
    h.shared.setLatency(adjustment: -0.15)
    #expect(h.shared.latencyTicks.load(ordering: .relaxed) == HostClock.ticks(seconds: 0.2 - 0.15))
    h.shared.setLatency(adjustment: -1)
    #expect(h.shared.latencyTicks.load(ordering: .relaxed) == 0)
}

@Test func capacitiesAreSizedInTicks() {
    // 4096 frames at 48 kHz = 85.3 ms → 35 ticks of 2.5 ms.
    #expect(PlayerShared.historyCapacity(latency: 0, sampleRate: 48_000) == 35 + 2)
    #expect(PlayerShared.historyCapacity(latency: 0.2, sampleRate: 48_000) == 80 + 35 + 2)
    #expect(PlayerShared.stagingCapacity(sampleRate: 48_000) == 2 * 35 + 4)
}

@Test func fixedQueueIsFIFOAndBounded() {
    var q = FixedQueue<Int>(capacity: 3)
    let pushes = [q.push(1), q.push(2), q.push(3), q.push(4)]
    #expect(pushes == [true, true, true, false])
    let a = q.pop(), b = q.pop()
    #expect(a == 1 && b == 2)
    let c = q.push(5)
    #expect(c)
    var other = FixedQueue<Int>(capacity: 1)
    let moved = q.move(into: &other)
    #expect(moved == 1)
    let rest = [q.pop(), q.pop(), other.pop()]
    #expect(rest == [5, nil, 3])
}

private final class TestClock: Sendable {
    private let value: Atomic<UInt64>
    init(_ v: UInt64) { value = Atomic(v) }
    var now: UInt64 {
        get { value.load(ordering: .relaxed) }
        set { value.store(newValue, ordering: .relaxed) }
    }
}

private final class Received: Sendable {
    private let events = Mutex<[PlaybackEvent]>([])
    func append(_ e: PlaybackEvent) { events.withLock { $0.append(e) } }
    var all: [PlaybackEvent] { events.withLock { $0 } }

    /// Returns once `count` events have arrived. Gives up after 10 seconds,
    /// so a missing event fails the test rather than hanging it.
    func wait(forCount count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while all.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

@Test func mutedChannelsReplaceTheLastSet() throws {
    let h = try Harness()
    h.shared.send(.mutedChannels(ChannelMask([0, 2])))
    h.run(seconds: 0.5)
    #expect(h.state().voices.prefix(4).map { $0.flags.contains(.muted) } == [true, false, true, false])
    h.shared.send(.mutedChannels(ChannelMask([0, 1, 2, 3])))
    h.run(seconds: 0.5)
    #expect(h.left.allSatisfy { abs($0) < 1e-4 })
    #expect(h.state().channelVU.allSatisfy { $0.left < 0.05 && $0.right < 0.05 })
    h.shared.send(.mutedChannels(ChannelMask()))
    h.run(seconds: 0.5)
    #expect(h.left.contains { abs($0) > 1e-3 })
}

@Test func recentOutputIsWhatIsAudibleNow() throws {
    let h = try Harness(bufferFrames: 512)
    let latency = 0.25
    h.shared.setLatency(reported: latency)
    var rendered: [Float] = []
    for _ in 0..<200 {
        h.callback()
        rendered += h.left
    }
    // `hostTime` is when the next callback's first frame reaches the output.
    let heard = rendered.count - Int(latency * Double(sampleRate))
    let audio = h.shared.audio(atHostTime: h.hostTime, frames: PlayerShared.maxOutputWindow)
    // Host stamps are rounded, so allow a frame either way.
    let matches = (-1...1).contains { shift in
        audio.left == Array(rendered[(heard + shift - PlayerShared.maxOutputWindow)..<(heard + shift)])
    }
    #expect(matches)
    #expect(audio.left.contains { $0 != 0 })
}

@Test func changingLatencyKeepsRecentOutput() throws {
    let h = try Harness(bufferFrames: 512)
    h.run(seconds: 0.5)
    let before = h.shared.audio(atHostTime: h.hostTime, frames: 1024)
    #expect(before.left.contains { $0 != 0 })
    h.shared.setLatency(reported: 0.1)
    let later = h.hostTime + ms(100)
    #expect(h.shared.audio(atHostTime: later, frames: 1024) == before)
}
