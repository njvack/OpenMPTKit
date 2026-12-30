import Foundation
import Synchronization
import Testing
@testable import OpenMPTKit

// Drives the render core directly, so tick splitting, snapshots and events are
// tested without an audio device (and on Linux).

private let sampleRate = 48_000

private final class Harness {
    let core: RenderCore
    let shared: PlayerShared
    /// The frame the next buffer starts at.
    var frame: Int64 = 0
    var left: [Float]
    var right: [Float]

    init(bufferFrames: Int = 512) throws {
        let renderer = Renderer(module: try Module(data: Fixtures.modData), sampleRate: sampleRate)
        shared = PlayerShared(channels: renderer.numChannels, voicesPerSlot: renderer.numChannels + 16, sampleRate: sampleRate)
        shared.setPaused(false)
        core = RenderCore(renderer: renderer, shared: shared)
        left = Array(repeating: 0, count: bufferFrames)
        right = Array(repeating: 0, count: bufferFrames)
    }

    func render() {
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                core.render(left: l.baseAddress!, right: r.baseAddress!, frames: l.count, at: frame)
            }
        }
        frame += Int64(left.count)
    }

    func run(seconds: Double) {
        for _ in 0..<Int(seconds * Double(sampleRate)) / left.count { render() }
    }

    func state(at frame: Int64? = nil) -> PlaybackState { shared.state(at: frame ?? self.frame) }

    /// All events so far, without timing.
    func drainEvents() -> [PlaybackEvent] { shared.takeEvents(upTo: .max) }
}

private let tickFrames = 960  // MOD default: speed 6, tempo 125 → 20 ms per tick

@Test func tickSplittingDoesNotChangeTheAudio() throws {
    // Render 3 s through the core (split at every tick boundary) and
    // straight through libopenmpt; the output must be bit-identical.
    let h = try Harness(bufferFrames: 700)  // odd size so buffers straddle ticks
    let plain = try Module(data: Fixtures.modData)
    let n = 700
    var pl = [Float](repeating: 0, count: n), pr = pl
    for _ in 0..<(3 * sampleRate / n) {
        h.render()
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
    let start = h.frame
    h.run(seconds: 0.5)
    // Sample the middle of each of the first 20 ticks; tick numbers must
    // step 0,1,...,5,0,1,... and rows advance every 6 ticks.
    for k in 0..<20 {
        let mid = start + Int64(k * tickFrames + tickFrames / 2)
        let s = h.state(at: mid)
        #expect(s.tick == k % 6, "tick \(k)")
        #expect(s.row == k / 6, "tick \(k)")
        #expect(s.ticksPerRow == 6)
        #expect(abs(s.tickProgress - 0.5) < 0.01, "tick \(k)")
    }
}

@Test func playheadExtrapolatesWithinTick() throws {
    let h = try Harness()
    let start = h.frame
    h.run(seconds: 0.5)
    let t0 = start + Int64(5 * tickFrames + 10)
    let a = h.state(at: t0)
    let b = h.state(at: t0 + 480)  // +10 ms, same tick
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

@Test func seekIsReportedAndShownRightAway() throws {
    let h = try Harness()
    h.run(seconds: 0.25)
    _ = h.drainEvents()
    h.core.apply(.seekOrderRow(order: 1, row: 32), at: h.frame)
    #expect(h.state().order == 1 && h.state().row == 32)
    h.render()
    let events = h.drainEvents()
    guard case let .seeked(order, row, seconds)? = events.first else {
        Issue.record("expected .seeked first, got \(events)")
        return
    }
    #expect(order == 1 && row == 32)
    #expect(seconds > 0)
    #expect(events.contains(.row(order: 1, pattern: 0, row: 32)))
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
}

@Test func eventsAreDeliveredWhenAudible() async throws {
    let h = try Harness()
    let clock = TestClock()
    let received = Received()
    let shared = h.shared
    shared.attach(to: clock)
    let stream = shared.subscribe()
    let pump = Task { await shared.runEventPump(interval: .milliseconds(1)) }
    let reader = Task { for await e in stream { received.append(e) } }
    defer { pump.cancel(); reader.cancel() }

    h.run(seconds: 0.2)  // renders .started, row 0 and row 1 (at 120 ms)

    clock.frame = 4800
    try await received.wait(forCount: 2)
    try await Task.sleep(for: .milliseconds(50))  // time for row 1 to arrive too early
    #expect(received.all == [.started, .row(order: 0, pattern: 0, row: 0)])

    clock.frame = 6000
    try await received.wait(forCount: 3)
    #expect(received.all == [.started, .row(order: 0, pattern: 0, row: 0), .row(order: 0, pattern: 0, row: 1)])
}

private final class TestClock: PlaybackClock {
    private let value = Atomic<Int64>(0)
    var frame: Int64 {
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
    h.core.apply(.mutedChannels(ChannelMask([0, 2])), at: h.frame)
    h.run(seconds: 0.5)
    #expect(h.state().voices.prefix(4).map { $0.flags.contains(.muted) } == [true, false, true, false])
    h.core.apply(.mutedChannels(ChannelMask([0, 1, 2, 3])), at: h.frame)
    h.run(seconds: 0.5)
    #expect(h.left.allSatisfy { abs($0) < 1e-4 })
    #expect(h.state().channelVU.allSatisfy { $0.left < 0.05 && $0.right < 0.05 })
    h.core.apply(.mutedChannels(ChannelMask()), at: h.frame)
    h.run(seconds: 0.5)
    #expect(h.left.contains { abs($0) > 1e-3 })
}

@Test func recentOutputIsWhatIsAudibleNow() throws {
    let h = try Harness()
    var rendered: [Float] = []
    for _ in 0..<200 {
        h.render()
        rendered += h.left
    }
    let heard = rendered.count - sampleRate
    let audio = h.shared.audio(at: Int64(heard), frames: PlayerShared.maxOutputWindow)
    #expect(audio.left == Array(rendered[(heard - PlayerShared.maxOutputWindow)..<heard]))
    #expect(audio.left.contains { $0 != 0 })

    h.shared.setPaused(true)
    #expect(h.shared.audio(at: Int64(heard), frames: 100).left.allSatisfy { $0 == 0 })
}

@Test func goingBackToARowSoundsTheSame() throws {
    let h = try Harness(bufferFrames: 480)
    h.run(seconds: 3)
    let row = try #require(h.shared.rowStart(atOrAfter: 60_000))
    #expect(row.frame == 63_360)  // row 11
    #expect(row.order == 0 && row.row == 11)
    let before = h.shared.output.withLock { $0.audio(from: row.frame, frames: 4800) }
    #expect(before.left.contains { $0 != 0 })

    h.shared.removeAll(after: row.frame)
    h.core.goBack(to: row)
    h.frame = row.frame
    h.run(seconds: 0.5)
    let after = h.shared.output.withLock { $0.audio(from: row.frame, frames: 4800) }
    let state = h.state(at: row.frame + 1)
    #expect(state.order == 0 && state.row == 11 && state.tick == 0)
    #expect(abs(state.positionSeconds - 11 * 0.12) < 1e-3)

    // Not bit-identical, but far below what anyone could hear.
    let error = zip(before.left, after.left).map { ($0 - $1) * ($0 - $1) }.reduce(0, +)
    let power = before.left.map { $0 * $0 }.reduce(0, +)
    #expect(error < power / 100)
}
