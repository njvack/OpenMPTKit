import Clibopenmpt
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Internals shared by `Player` and its render thread.
//
// Threading model:
//  - Control calls (seek, pause, ...) enqueue a `Command` under a mutex.
//    Callers are never real-time, so blocking briefly there is fine.
//  - The render thread splits each callback at libopenmpt tick boundaries
//    and records one snapshot per tick, plus events (rows, seeks, ...).
//    It only ever *tries* each lock (`withLockIfAvailable`); if a lock is
//    busy, commands wait for the next callback and snapshots/events wait in
//    render-owned staging queues. The render thread never blocks, never
//    allocates and never calls user code.
//  - Readers copy snapshots out of the shared ring under its lock and
//    extrapolate within the tick. An event pump task moves events out of
//    the shared queue and delivers each when it becomes audible.

// MARK: - Host clock

enum HostClock {
    /// Host-time ticks per second (mach ticks on Apple, nanoseconds elsewhere).
    static let ticksPerSecond: Double = {
        #if canImport(Darwin)
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return 1e9 * Double(tb.denom) / Double(tb.numer)
        #else
        return 1e9
        #endif
    }()

    static func now() -> UInt64 {
        #if canImport(Darwin)
        return mach_absolute_time()
        #else
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
        #endif
    }

    static func ticks(seconds: Double) -> UInt64 {
        seconds <= 0 ? 0 : UInt64(seconds * ticksPerSecond)
    }
}

// MARK: - Fixed-capacity FIFO

/// Fixed-capacity FIFO; storage is allocated once. Uniquely owned
/// (~Copyable), so it is safe to move between threads.
struct FixedQueue<Element>: ~Copyable, @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Element>
    let capacity: Int
    private var head = 0
    private(set) var count = 0

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
    }

    deinit {
        for i in 0..<count { (storage + (head + i) % capacity).deinitialize(count: 1) }
        storage.deallocate()
    }

    var isEmpty: Bool { count == 0 }
    var isFull: Bool { count == capacity }

    /// Returns false (dropping `element`) if full.
    mutating func push(_ element: Element) -> Bool {
        guard count < capacity else { return false }
        (storage + (head + count) % capacity).initialize(to: element)
        count += 1
        return true
    }

    mutating func pop() -> Element? {
        guard count > 0 else { return nil }
        let e = (storage + head).move()
        head = (head + 1) % capacity
        count -= 1
        return e
    }

    /// Move elements into `other` until this queue is empty or `other` is
    /// full. Returns how many moved.
    @discardableResult
    mutating func move(into other: inout FixedQueue<Element>) -> Int {
        var n = 0
        while count > 0 && !other.isFull {
            _ = other.push(pop()!)
            n += 1
        }
        return n
    }
}

// MARK: - Commands

enum Command: Sendable {
    case seekSeconds(Double)
    case seekOrderRow(order: Int, row: Int)
    case selectSubsong(Int, loop: LoopSection?)
    case looping(Looping)
    case renderParameter(Module.RenderParameter)
    case control(Module.Control)
    case mutedChannels(ChannelMask)
    case paused(Bool)
    case stop
}

/// A set of pattern channels that fits in a command without allocating.
struct ChannelMask: Sendable, Hashable {
    /// libopenmpt's limit on mixer channels; pattern channels are fewer.
    static let capacity = 256
    private var words: SIMD4<UInt64> = .zero

    init(_ channels: some Sequence<Int> = []) {
        for channel in channels {
            words[channel / 64] |= 1 << UInt64(channel % 64)
        }
    }

    func contains(_ channel: Int) -> Bool {
        words[channel / 64] & (1 << UInt64(channel % 64)) != 0
    }
}

typealias CommandQueue = FixedQueue<Command>

// MARK: - Events

/// POD event record written on the render thread.
struct RawEvent: Sendable {
    enum Kind: UInt8, Sendable { case started, paused, resumed, stopped, seeked, row, subsong, ended }
    /// Render host time (before output latency).
    var stamp: UInt64
    var kind: Kind
    var a: Int32 = 0
    var b: Int32 = 0
    var c: Int32 = 0
    var seconds: Double = 0

    var event: PlaybackEvent {
        switch kind {
        case .started: .started
        case .paused: .paused
        case .resumed: .resumed
        case .stopped: .stopped
        case .seeked: .seeked(order: Int(a), row: Int(b), seconds: seconds)
        case .row: .row(order: Int(a), pattern: Int(b), row: Int(c))
        case .subsong: .subsongChanged(Int(a))
        case .ended: .ended
        }
    }
}

typealias EventQueue = FixedQueue<RawEvent>

// MARK: - Snapshots

/// Trivial (POD) part of a snapshot; VU levels and voices live in parallel
/// buffers.
struct Snapshot {
    /// Render host time at which this state starts (before latency).
    var stamp: UInt64 = 0
    /// Frames this state lasts (the tick length); 0 = don't extrapolate.
    var frames: Int32 = 0
    var positionSeconds: Double = 0
    var tempo: Double = 0
    var order: Int32 = 0
    var pattern: Int32 = 0
    var row: Int32 = 0
    var tick: Int32 = 0
    var ticksPerRow: Int32 = 0
    var speed: Int32 = 0
    var playingChannels: Int32 = 0
    var subsong: Int32 = 0
    var voiceCount: Int32 = 0
    var isPaused = false
    var hasEnded = false
}

/// Fixed-capacity ring of snapshots, oldest overwritten first.
/// Uniquely owned (~Copyable) storage: safe to move between threads.
struct SnapshotRing: ~Copyable, @unchecked Sendable {
    let capacity: Int
    let channels: Int
    /// Voice entries stored per snapshot (0 disables voice capture).
    let voicesPerSlot: Int
    private let slots: UnsafeMutablePointer<Snapshot>
    private let vu: UnsafeMutablePointer<ChannelVU>
    private let voices: UnsafeMutablePointer<openmpt_voice_state>
    /// Number of valid snapshots (≤ capacity).
    private(set) var count = 0
    /// Slot the next append writes to.
    private var next = 0

    init(capacity: Int, channels: Int, voicesPerSlot: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        self.channels = channels
        self.voicesPerSlot = voicesPerSlot
        slots = .allocate(capacity: capacity)
        slots.initialize(repeating: Snapshot(), count: capacity)
        let vuCount = max(1, capacity * channels)
        vu = .allocate(capacity: vuCount)
        vu.initialize(repeating: .zero, count: vuCount)
        let voiceCount = max(1, capacity * voicesPerSlot)
        voices = .allocate(capacity: voiceCount)
        voices.initialize(repeating: openmpt_voice_state(), count: voiceCount)
    }

    deinit {
        slots.deallocate()
        vu.deallocate()
        voices.deallocate()
    }

    private func slotIndex(age: Int) -> Int {
        // age 0 = newest
        (next - 1 - age + capacity * 2) % capacity
    }

    private func vuBuffer(_ i: Int) -> UnsafeMutableBufferPointer<ChannelVU> {
        UnsafeMutableBufferPointer(start: vu + i * channels, count: channels)
    }

    private func voiceBuffer(_ i: Int) -> UnsafeMutableBufferPointer<openmpt_voice_state> {
        UnsafeMutableBufferPointer(start: voices + i * voicesPerSlot, count: voicesPerSlot)
    }

    /// Reserve the next slot and let `fill` write it in place. `fill` must
    /// set `voiceCount` to the number of voice entries it wrote.
    mutating func append(
        _ fill: (inout Snapshot, UnsafeMutableBufferPointer<ChannelVU>, UnsafeMutableBufferPointer<openmpt_voice_state>) -> Void
    ) {
        let i = next
        fill(&slots[i], vuBuffer(i), voiceBuffer(i))
        slots[i].voiceCount = min(max(0, slots[i].voiceCount), Int32(voicesPerSlot))
        next = (next + 1) % capacity
        count = min(count + 1, capacity)
    }

    /// Copy every snapshot, oldest first, into `other` (keeping the newest
    /// if `other` is smaller). Does not allocate.
    func copyAll(into other: inout SnapshotRing) {
        precondition(other.channels == channels && other.voicesPerSlot == voicesPerSlot)
        for age in stride(from: count - 1, through: 0, by: -1) {
            let i = slotIndex(age: age)
            let src = slots[i]
            let srcVU = vu + i * channels
            let srcVoices = voices + i * voicesPerSlot
            other.append { s, dstVU, dstVoices in
                s = src
                if let base = dstVU.baseAddress { base.update(from: srcVU, count: channels) }
                if let base = dstVoices.baseAddress { base.update(from: srcVoices, count: Int(src.voiceCount)) }
            }
        }
    }

    /// Move every snapshot into `other`, leaving this ring empty.
    mutating func drain(into other: inout SnapshotRing) {
        copyAll(into: &other)
        count = 0
    }

    /// The state at render time `stamp`: the newest snapshot that started
    /// at or before it (the oldest kept if all are later), extrapolated by
    /// the time since it started, up to its length. Nil if empty.
    /// Allocates (reader side only).
    func state(atRenderTime stamp: UInt64, sampleRate: Int) -> PlaybackState? {
        guard count > 0 else { return nil }
        var chosen = slotIndex(age: count - 1)
        for age in 0..<count {
            let i = slotIndex(age: age)
            if slots[i].stamp <= stamp { chosen = i; break }
        }
        let s = slots[chosen]

        var elapsedFrames = 0.0
        if s.frames > 0, !s.isPaused, !s.hasEnded, stamp > s.stamp {
            let seconds = Double(stamp - s.stamp) / HostClock.ticksPerSecond
            elapsedFrames = min(seconds * Double(sampleRate), Double(s.frames))
        }
        let progress = s.frames > 0 ? min(elapsedFrames / Double(s.frames), 0.999_999) : 0

        return PlaybackState(
            positionSeconds: s.positionSeconds + elapsedFrames / Double(sampleRate),
            order: Int(s.order),
            pattern: Int(s.pattern),
            row: Int(s.row),
            tick: Int(s.tick),
            ticksPerRow: Int(s.ticksPerRow),
            tickProgress: progress,
            speed: Int(s.speed),
            tempo: s.tempo,
            playingChannels: Int(s.playingChannels),
            subsong: Int(s.subsong),
            channelVU: Array(vuBuffer(chosen)),
            voices: voiceBuffer(chosen).prefix(Int(s.voiceCount)).map {
                VoiceState($0).advanced(byFrames: elapsedFrames)
            },
            isPaused: s.isPaused,
            hasEnded: s.hasEnded
        )
    }
}

extension VoiceState {
    /// Extrapolate the play position by `frames` output frames, following
    /// the loop (including ping-pong). Increment is constant within a tick.
    func advanced(byFrames frames: Double) -> VoiceState {
        guard frames > 0, isActive, !flags.contains(.opl), increment > 0 else { return self }
        var v = self
        let delta = increment * frames
        let looping = flags.contains(.loop) || flags.contains(.sustainLoop)
        let ls = Double(loopStart), le = Double(loopEnd), span = le - ls
        let backwards = flags.contains(.backwards)

        if looping && span > 0 && position >= ls {
            if flags.contains(.pingPongLoop) {
                // Unfold the ping-pong into a 2*span cycle.
                var u = backwards ? 2 * span - (position - ls) : position - ls
                u = (u + delta).truncatingRemainder(dividingBy: 2 * span)
                if u < span {
                    v.position = ls + u
                    v.flags.remove(.backwards)
                } else {
                    v.position = ls + 2 * span - u
                    v.flags.insert(.backwards)
                }
            } else if backwards {
                let d = (le - position + delta).truncatingRemainder(dividingBy: span)
                v.position = le - d
            } else {
                let d = (position - ls + delta).truncatingRemainder(dividingBy: span)
                v.position = ls + d
            }
        } else if backwards {
            v.position = max(0, position - delta)
        } else {
            v.position = min(Double(length), position + delta)
        }
        return v
    }
}

// MARK: - Shared state

/// The thread-safe half of a player: everything both the render thread and
/// other threads touch.
final class PlayerShared: Sendable {
    let commands: Mutex<CommandQueue>
    let events: Mutex<EventQueue>
    let snapshots: Mutex<SnapshotRing>
    let output: Mutex<OutputHistory>
    /// Total latency used for lookups (reported + adjustment), in host ticks.
    let latencyTicks = Atomic<UInt64>(0)
    let channels: Int
    let voicesPerSlot: Int
    let sampleRate: Int
    /// Reported latency and user adjustment, in seconds. Non-real-time only.
    private let latency = Mutex<(reported: Double, adjustment: Double)>((0, 0))
    private let subscribers = Mutex<(next: Int, continuations: [Int: AsyncStream<PlaybackEvent>.Continuation])>((0, [:]))

    static let commandCapacity = 256
    /// Shared event queue. The pump drains it every few milliseconds, so
    /// filling it would take the pump being starved for minutes.
    static let eventCapacity = 8192
    static let stagingEventCapacity = 1024

    /// Largest render callback we plan for. Core Audio typically asks for
    /// 128...1024 frames; 4096 covers large-buffer and low-power cases.
    static let maxCallbackFrames = 4096
    /// Shortest tick we plan for: 2.5 ms (tempo 1000, the most any format
    /// allows).
    static let minTickSeconds = 0.0025

    static func maxTicks(seconds: Double) -> Int {
        Int((max(0, seconds) / minTickSeconds).rounded(.up))
    }

    /// Shared-ring slots (one per tick) for lookups `latency` seconds back:
    /// the ticks in the latency window plus one maximal callback, since a
    /// callback publishes all its ticks at once, plus a two-slot pad.
    static func historyCapacity(latency: Double, sampleRate: Int) -> Int {
        maxTicks(seconds: latency)
            + maxTicks(seconds: Double(maxCallbackFrames) / Double(sampleRate))
            + 2
    }

    /// Staging-ring slots: two maximal callbacks' worth of ticks, so one
    /// missed try-lock loses nothing.
    static func stagingCapacity(sampleRate: Int) -> Int {
        2 * maxTicks(seconds: Double(maxCallbackFrames) / Double(sampleRate)) + 4
    }

    /// Longest stretch of recent output a reader can ask for.
    static let maxOutputWindow = 8192

    /// Frames of output to keep for lookups `latency` seconds back: the
    /// longest window, the latency, and one maximal callback, which is
    /// published before it is heard.
    static func outputCapacity(latency: Double, sampleRate: Int) -> Int {
        maxOutputWindow + Int((max(0, latency) * Double(sampleRate)).rounded(.up)) + maxCallbackFrames
    }

    /// `initialCapacity` overrides the latency-derived ring size (tests).
    init(channels: Int, voicesPerSlot: Int, sampleRate: Int, initialCapacity: Int? = nil) {
        self.channels = channels
        self.voicesPerSlot = voicesPerSlot
        self.sampleRate = sampleRate
        commands = Mutex(CommandQueue(capacity: Self.commandCapacity))
        events = Mutex(EventQueue(capacity: Self.eventCapacity))
        let capacity = initialCapacity ?? Self.historyCapacity(latency: 0, sampleRate: sampleRate)
        snapshots = Mutex(SnapshotRing(capacity: capacity, channels: channels, voicesPerSlot: voicesPerSlot))
        output = Mutex(OutputHistory(capacity: Self.outputCapacity(latency: 0, sampleRate: sampleRate), sampleRate: sampleRate))
    }

    func send(_ command: Command) {
        _ = commands.withLock { $0.push(command) }
    }

    // MARK: Latency

    var historyCapacity: Int { snapshots.withLock { $0.capacity } }

    /// Set the latency the output reports and/or a user adjustment (which
    /// may be negative). Updates lookups and event timing, and resizes the
    /// shared ring and the output history to fit. Never called from the render thread.
    func setLatency(reported: Double? = nil, adjustment: Double? = nil) {
        let total = latency.withLock { l -> Double in
            if let reported { l.reported = max(0, reported) }
            if let adjustment { l.adjustment = adjustment }
            return max(0, l.reported + l.adjustment)
        }
        latencyTicks.store(HostClock.ticks(seconds: total), ordering: .relaxed)

        resizeOutput(latency: total)
        let wanted = Self.historyCapacity(latency: total, sampleRate: sampleRate)
        guard wanted != historyCapacity else { return }
        // Allocate outside the lock; the render thread only try-locks, so
        // holding the lock for the copy just defers its publish.
        var fresh: SnapshotRing? = SnapshotRing(capacity: wanted, channels: channels, voicesPerSlot: voicesPerSlot)
        snapshots.withLock { ring in
            var replacement = fresh.take()!
            ring.copyAll(into: &replacement)
            ring = replacement
        }
    }

    private func resizeOutput(latency: Double) {
        let wanted = Self.outputCapacity(latency: latency, sampleRate: sampleRate)
        guard wanted != output.withLock({ $0.capacity }) else {
            return
        }
        // As in `setLatency`, allocate outside the lock.
        var fresh: OutputHistory? = OutputHistory(capacity: wanted, sampleRate: sampleRate)
        output.withLock { history in
            var replacement = fresh.take()!
            history.copyAll(into: &replacement)
            history = replacement
        }
    }

    // MARK: Output

    /// The last `frames` frames heard at `hostTime`.
    func audio(atHostTime hostTime: UInt64, frames: Int) -> StereoAudio {
        let lat = latencyTicks.load(ordering: .relaxed)
        let target = hostTime > lat ? hostTime - lat : 0
        return output.withLock { $0.audio(endingAt: target, frames: frames) }
    }

    // MARK: State

    /// The state audible at `hostTime`.
    func state(atHostTime hostTime: UInt64) -> PlaybackState {
        let lat = latencyTicks.load(ordering: .relaxed)
        let target = hostTime > lat ? hostTime - lat : 0
        // The ring always holds at least the initial snapshot.
        return snapshots.withLock { $0.state(atRenderTime: target, sampleRate: sampleRate) }!
    }

    // MARK: Events

    func subscribe() -> AsyncStream<PlaybackEvent> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let id = subscribers.withLock { s -> Int in
                let id = s.next
                s.next += 1
                s.continuations[id] = continuation
                return id
            }
            continuation.onTermination = { [weak self] _ in
                _ = self?.subscribers.withLock { $0.continuations.removeValue(forKey: id) }
            }
        }
    }

    func finishSubscribers() {
        let all = subscribers.withLock { s in
            let c = Array(s.continuations.values)
            s.continuations.removeAll()
            return c
        }
        for c in all { c.finish() }
    }

    /// Deliver events as they become audible until cancelled. `now` is the
    /// host clock (injectable for tests).
    func runEventPump(now: @Sendable () -> UInt64, maxSleep: Duration = .milliseconds(5)) async {
        var pending: [RawEvent] = []
        var head = 0
        while !Task.isCancelled {
            events.withLock { q in
                while let e = q.pop() { pending.append(e) }
            }
            let lat = latencyTicks.load(ordering: .relaxed)
            let t = now()
            while head < pending.count, pending[head].stamp &+ lat <= t {
                let event = pending[head].event
                let targets = subscribers.withLock { Array($0.continuations.values) }
                for c in targets { c.yield(event) }
                head += 1
            }
            if head > 256 {
                pending.removeFirst(head)
                head = 0
            }
            var sleep = maxSleep
            if head < pending.count {
                let due = pending[head].stamp &+ lat
                let wait = Duration.nanoseconds(Int64(Double(due > t ? due - t : 0) / HostClock.ticksPerSecond * 1e9))
                sleep = min(sleep, max(wait, .microseconds(500)))
            }
            try? await Task.sleep(for: sleep)
        }
    }
}

// MARK: - Render-thread core

/// Owned by the render thread. Not Sendable; `Player` hands it to the
/// audio render block through an unchecked box, and nothing else touches it.
final class RealtimeCore {
    let renderer: Renderer
    let shared: PlayerShared
    private var staging: SnapshotRing
    private var stagedOutput: OutputHistory
    private var stagedEvents = EventQueue(capacity: PlayerShared.stagingEventCapacity)
    private let pending: UnsafeMutablePointer<Command>
    private var paused = false
    private var stopped = false
    private var ended = false
    private var started = false
    private var lastOrder: Int32 = -1
    private var lastRow: Int32 = -1
    private var lastSubsong: Int32 = .min
    private var looper: Looper
    private var mutedChannels = ChannelMask()
    /// Events dropped because both event queues were full (should stay 0).
    private(set) var droppedEvents = 0

    init(renderer: Renderer, shared: PlayerShared, loop: LoopSection? = nil, stagingCapacity: Int? = nil) {
        self.renderer = renderer
        self.shared = shared
        staging = SnapshotRing(
            capacity: stagingCapacity ?? PlayerShared.stagingCapacity(sampleRate: renderer.sampleRate),
            channels: renderer.numChannels,
            voicesPerSlot: shared.voicesPerSlot
        )
        // Two maximal callbacks, so one missed try-lock loses nothing.
        stagedOutput = OutputHistory(capacity: 2 * PlayerShared.maxCallbackFrames, sampleRate: renderer.sampleRate)
        pending = .allocate(capacity: PlayerShared.commandCapacity)
        lastSubsong = Int32(renderer.module.selectedSubsong)
        looper = Looper(section: loop, sampleRate: renderer.sampleRate)
        looper.arm(renderer.module)
        // Publish an initial snapshot (stamp 0) so readers always see a state.
        snapshot(stamp: 0, frames: 0)
        shared.snapshots.withLock { staging.drain(into: &$0) }
    }

    deinit {
        pending.deallocate()
    }

    /// Render `frames` frames. `hostTime` is when the first frame reaches
    /// the output (before presentation latency); `ticksPerFrame` converts
    /// frame offsets to host time.
    func render(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frames: Int,
        hostTime: UInt64,
        ticksPerFrame: Double
    ) {
        func stamp(_ offset: Int) -> UInt64 { max(1, hostTime &+ UInt64(Double(offset) * ticksPerFrame)) }

        applyCommands(at: stamp(0))

        var done = 0
        while done < frames {
            if !paused, !ended, looper.isFadeComplete {
                ended = true
                snapshot(stamp: stamp(done), frames: 0)
                emit(RawEvent(stamp: stamp(done), kind: .ended))
            }
            if paused || ended {
                (left + done).update(repeating: 0, count: frames - done)
                (right + done).update(repeating: 0, count: frames - done)
                break
            }
            let tick = renderer.module.tickState
            let startsTick = tick.framesUntilTickEnd == 0
            // At a tick boundary, render one frame so libopenmpt processes
            // the new tick; then snapshot it and render the rest of the tick.
            let n = startsTick ? 1 : min(frames - done, tick.framesUntilTickEnd, looper.framesUntilSilent)
            let produced = renderer.render(left: left + done, right: right + done, frameCount: n)
            if startsTick {
                looper.countLoops(renderer.module)
            }
            looper.fade(left: left + done, right: right + done, frames: produced)
            if produced < n {
                (left + done + produced).update(repeating: 0, count: n - produced)
                (right + done + produced).update(repeating: 0, count: n - produced)
                ended = true
                snapshot(stamp: stamp(done + produced), frames: 0)
                emit(RawEvent(stamp: stamp(done + produced), kind: .ended))
            } else if startsTick && !renderer.module.tickState.isFading {
                tickStarted(stamp: stamp(done + 1))
            }
            done += n
        }
        stagedOutput.append(left: left, right: right, frames: frames, stamp: stamp(0))
        publish()
    }

    private func tickStarted(stamp: UInt64) {
        if !started {
            started = true
            emit(RawEvent(stamp: stamp, kind: .started))
        }
        let t = renderer.module.tickState
        // The snapshot is taken one frame into the tick; it lasts the rest.
        snapshot(stamp: stamp, frames: max(0, t.framesPerTick - 1))

        let m = renderer.module
        let order = Int32(m.currentOrder), row = Int32(m.currentRow), subsong = Int32(m.selectedSubsong)
        if t.tick == 0 || order != lastOrder || row != lastRow {
            emit(RawEvent(stamp: stamp, kind: .row, a: order, b: Int32(m.currentPattern), c: row))
        }
        if subsong != lastSubsong {
            emit(RawEvent(stamp: stamp, kind: .subsong, a: subsong))
        }
        lastOrder = order
        lastRow = row
        lastSubsong = subsong
    }

    private func applyCommands(at stamp: UInt64) {
        let n = shared.commands.withLockIfAvailable { q -> Int in
            var i = 0
            while let c = q.pop() { (pending + i).initialize(to: c); i += 1 }
            return i
        } ?? 0
        guard n > 0 else { return }
        var changed = false
        for i in 0..<n {
            switch (pending + i).move() {
            case .seekSeconds(let s):
                looper.seek(renderer.module, toSeconds: s)
                didSeek(at: stamp)
                changed = true
            case .seekOrderRow(let o, let r):
                renderer.seek(order: o, row: r)
                looper.restart(renderer.module)
                didSeek(at: stamp)
                changed = true
            case .selectSubsong(let s, let loop):
                renderer.selectSubsong(s)
                looper.section = loop
                looper.restart(renderer.module)
                ended = false
                changed = true
            case .looping(let l):
                looper.looping = l
                looper.arm(renderer.module)
            case .renderParameter(let p):
                renderer.setRenderParameter(p)
            case .control(let c):
                renderer.setControl(c)
            case .mutedChannels(let muted):
                for channel in 0..<renderer.numChannels where muted.contains(channel) != mutedChannels.contains(channel) {
                    renderer.setMuted(muted.contains(channel), channel: channel)
                }
                mutedChannels = muted
            case .paused(let p):
                if p && !paused {
                    paused = true
                    emit(RawEvent(stamp: stamp, kind: .paused))
                    changed = true
                } else if !p && paused {
                    paused = false
                    if stopped {
                        stopped = false
                        started = false  // the next tick emits .started
                    } else {
                        emit(RawEvent(stamp: stamp, kind: .resumed))
                    }
                    changed = true
                }
            case .stop:
                if !stopped {
                    paused = true
                    stopped = true
                    looper.seek(renderer.module, toSeconds: 0)
                    ended = false
                    lastOrder = -1
                    lastRow = -1
                    emit(RawEvent(stamp: stamp, kind: .stopped))
                    changed = true
                }
            }
        }
        if changed {
            // Make the new state visible right away; it lasts until the
            // next tick snapshot, so it is not extrapolated.
            snapshot(stamp: stamp, frames: 0)
        }
    }

    private func didSeek(at stamp: UInt64) {
        ended = false
        let m = renderer.module
        lastOrder = -1
        lastRow = -1
        emit(RawEvent(stamp: stamp, kind: .seeked,
                      a: Int32(m.currentOrder), b: Int32(m.currentRow), seconds: m.positionSeconds + looper.positionOffset))
    }

    private func emit(_ event: RawEvent) {
        if !stagedEvents.push(event) { droppedEvents += 1 }
    }

    /// Stage a snapshot of the module's current state.
    private func snapshot(stamp: UInt64, frames: Int) {
        let module = renderer.module
        let tick = module.tickState
        let paused = self.paused, ended = self.ended
        let positionSeconds = module.positionSeconds + looper.positionOffset
        let gain = looper.gain
        staging.append { s, vu, voices in
            s.stamp = stamp
            s.frames = Int32(clamping: frames)
            s.positionSeconds = positionSeconds
            s.tempo = module.currentTempo
            s.order = Int32(module.currentOrder)
            s.pattern = Int32(module.currentPattern)
            s.row = Int32(module.currentRow)
            s.tick = Int32(tick.tick)
            s.ticksPerRow = Int32(tick.ticksPerRow)
            s.speed = Int32(module.currentSpeed)
            s.playingChannels = Int32(module.currentPlayingChannels)
            s.subsong = Int32(module.selectedSubsong)
            s.isPaused = paused
            s.hasEnded = ended
            for c in 0..<vu.count {
                vu[c] = ChannelVU(left: module.channelVULeft(c) * gain, right: module.channelVURight(c) * gain)
            }
            s.voiceCount = voices.isEmpty ? 0 : Int32(module.voiceStates(into: voices))
        }
    }

    private func publish() {
        _ = shared.snapshots.withLockIfAvailable { staging.drain(into: &$0) }
        _ = shared.output.withLockIfAvailable { stagedOutput.drain(into: &$0) }
        if !stagedEvents.isEmpty {
            _ = shared.events.withLockIfAvailable { stagedEvents.move(into: &$0) }
        }
    }
}
