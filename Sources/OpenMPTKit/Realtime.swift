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
//  - The render thread only ever *tries* each lock
//    (`withLockIfAvailable`). If a lock is busy it carries on: commands
//    wait until the next callback, snapshots wait in a render-thread-owned
//    staging ring. The render thread therefore never blocks, never
//    allocates, and never calls user code.
//  - Readers copy snapshots out of the shared ring under its lock.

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

// MARK: - Commands

enum Command: Sendable {
    case seekSeconds(Double)
    case seekOrderRow(order: Int, row: Int)
    case selectSubsong(Int)
    case repeatCount(Int)
    case renderParameter(Module.RenderParameter)
    case control(Module.Control)
    case paused(Bool)
}

/// Fixed-capacity FIFO of commands; storage is allocated once.
/// Uniquely owned (~Copyable) storage: safe to move between threads.
struct CommandQueue: ~Copyable, @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Command>
    let capacity: Int
    private(set) var count = 0

    init(capacity: Int) {
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
    }

    deinit {
        storage.deinitialize(count: count)
        storage.deallocate()
    }

    /// Returns false (dropping the command) if the queue is full, which
    /// only happens if nothing has rendered for a long time.
    mutating func push(_ command: Command) -> Bool {
        guard count < capacity else { return false }
        (storage + count).initialize(to: command)
        count += 1
        return true
    }

    /// Move all queued commands into `destination` (which must hold
    /// `capacity` elements, uninitialized). Returns how many were moved.
    mutating func drain(into destination: UnsafeMutablePointer<Command>) -> Int {
        let n = count
        destination.moveInitialize(from: storage, count: n)
        count = 0
        return n
    }
}

// MARK: - Snapshots

/// Trivial (POD) part of a snapshot; VU levels and voices live in parallel
/// buffers.
struct Snapshot {
    var stamp: UInt64 = 0
    var positionSeconds: Double = 0
    var tempo: Double = 0
    var order: Int32 = 0
    var pattern: Int32 = 0
    var row: Int32 = 0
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

    /// Move every snapshot, oldest first, into `other`, leaving this ring
    /// empty. Does not allocate.
    mutating func drain(into other: inout SnapshotRing) {
        copyAll(into: &other)
        count = 0
    }

    /// Copy every snapshot, oldest first, into `other` (keeping the newest
    /// if `other` is smaller).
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

    /// The newest snapshot stamped at or before `stamp`; the oldest one if
    /// all are later; nil if empty. Allocates (reader side only).
    func state(atOrBefore stamp: UInt64, latency: UInt64) -> PlaybackState? {
        guard count > 0 else { return nil }
        var chosen = slotIndex(age: count - 1)
        for age in 0..<count {
            let i = slotIndex(age: age)
            if slots[i].stamp <= stamp { chosen = i; break }
        }
        let s = slots[chosen]
        return PlaybackState(
            hostTime: s.stamp == 0 ? 0 : s.stamp &+ latency,
            positionSeconds: s.positionSeconds,
            order: Int(s.order),
            pattern: Int(s.pattern),
            row: Int(s.row),
            speed: Int(s.speed),
            tempo: s.tempo,
            playingChannels: Int(s.playingChannels),
            subsong: Int(s.subsong),
            channelVU: Array(vuBuffer(chosen)),
            voices: voiceBuffer(chosen).prefix(Int(s.voiceCount)).map(VoiceState.init),
            isPaused: s.isPaused,
            hasEnded: s.hasEnded
        )
    }
}

// MARK: - Shared state

/// The thread-safe half of a player: everything both the render thread and
/// other threads touch.
final class PlayerShared: Sendable {
    let commands: Mutex<CommandQueue>
    let snapshots: Mutex<SnapshotRing>
    /// Total latency used for lookups (reported + adjustment), in host ticks.
    let latencyTicks = Atomic<UInt64>(0)
    let channels: Int
    let voicesPerSlot: Int
    let sampleRate: Int
    let sliceFrames: Int
    /// Reported latency and user adjustment, in seconds. Non-real-time only.
    private let latency = Mutex<(reported: Double, adjustment: Double)>((0, 0))

    static let commandCapacity = 256

    /// Largest render callback we plan for. Core Audio typically asks for
    /// 128...1024 frames; 4096 covers large-buffer and low-power cases.
    static let maxCallbackFrames = 4096

    /// Shared-ring slots needed for lookups `latency` seconds back: the
    /// latency itself, one maximal callback (a callback publishes all its
    /// slices at once), and a two-slice pad for rounding.
    static func historyCapacity(latency: Double, sampleRate: Int, sliceFrames: Int) -> Int {
        let latencySlices = Int((max(0, latency) * Double(sampleRate) / Double(sliceFrames)).rounded(.up))
        let callbackSlices = (maxCallbackFrames + sliceFrames - 1) / sliceFrames
        return latencySlices + callbackSlices + 2
    }

    /// Staging-ring slots: two maximal callbacks, so one missed try-lock
    /// loses nothing.
    static func stagingCapacity(sliceFrames: Int) -> Int {
        max(8, 2 * ((maxCallbackFrames + sliceFrames - 1) / sliceFrames))
    }

    /// `initialCapacity` overrides the latency-derived ring size (tests).
    init(channels: Int, voicesPerSlot: Int, sampleRate: Int, sliceFrames: Int, initialCapacity: Int? = nil) {
        self.channels = channels
        self.voicesPerSlot = voicesPerSlot
        self.sampleRate = sampleRate
        self.sliceFrames = sliceFrames
        commands = Mutex(CommandQueue(capacity: Self.commandCapacity))
        let capacity = initialCapacity
            ?? Self.historyCapacity(latency: 0, sampleRate: sampleRate, sliceFrames: sliceFrames)
        snapshots = Mutex(SnapshotRing(capacity: capacity, channels: channels, voicesPerSlot: voicesPerSlot))
    }

    var historyCapacity: Int { snapshots.withLock { $0.capacity } }

    /// Set the latency the output reports and/or a user adjustment (which
    /// may be negative). Updates lookups and resizes the shared ring to
    /// fit. Never called from the render thread: it may allocate.
    func setLatency(reported: Double? = nil, adjustment: Double? = nil) {
        let total = latency.withLock { l -> Double in
            if let reported { l.reported = max(0, reported) }
            if let adjustment { l.adjustment = adjustment }
            return max(0, l.reported + l.adjustment)
        }
        latencyTicks.store(HostClock.ticks(seconds: total), ordering: .relaxed)

        let wanted = Self.historyCapacity(latency: total, sampleRate: sampleRate, sliceFrames: sliceFrames)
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

    func send(_ command: Command) {
        _ = commands.withLock { $0.push(command) }
    }

    /// The state audible at `hostTime`.
    func state(atHostTime hostTime: UInt64) -> PlaybackState {
        let latency = latencyTicks.load(ordering: .relaxed)
        let target = hostTime > latency ? hostTime - latency : 0
        // The ring always holds at least the initial snapshot.
        return snapshots.withLock { $0.state(atOrBefore: target, latency: latency) }!
    }

    func events(
        pollInterval: Duration,
        now: @escaping @Sendable () -> UInt64
    ) -> AsyncStream<PlaybackEvent> {
        AsyncStream { continuation in
            let task = Task {
                var lastRow: (Int, Int, Int)? = nil
                var ended = false
                while !Task.isCancelled {
                    let s = self.state(atHostTime: now())
                    let row = (s.order, s.pattern, s.row)
                    if lastRow.map({ $0 != row }) ?? true {
                        lastRow = row
                        continuation.yield(.row(order: s.order, pattern: s.pattern, row: s.row))
                    }
                    if s.hasEnded != ended {
                        ended = s.hasEnded
                        if ended { continuation.yield(.ended) }
                    }
                    try? await Task.sleep(for: pollInterval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - Render-thread core

/// Owned by the render thread. Not Sendable; `Player` hands it to the
/// audio render block through an unchecked box, and nothing else touches it.
final class RealtimeCore {
    let renderer: Renderer
    let shared: PlayerShared
    let sliceFrames: Int
    private var staging: SnapshotRing
    private let pending: UnsafeMutablePointer<Command>
    private var paused = false
    private var ended = false
    private var lastStamp: UInt64 = 0

    init(renderer: Renderer, shared: PlayerShared, sliceFrames: Int, stagingCapacity: Int = 32) {
        precondition(sliceFrames > 0)
        self.renderer = renderer
        self.shared = shared
        self.sliceFrames = sliceFrames
        staging = SnapshotRing(capacity: stagingCapacity, channels: renderer.numChannels, voicesPerSlot: shared.voicesPerSlot)
        pending = .allocate(capacity: PlayerShared.commandCapacity)
        // Publish an initial snapshot (stamp 0) so readers always see a state.
        snapshot(stamp: 0)
        publish(blocking: true)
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
        applyCommands()

        var done = 0
        while done < frames {
            let n = min(sliceFrames, frames - done)
            var produced = 0
            if !paused && !ended {
                produced = renderer.render(left: left + done, right: right + done, frameCount: n)
                if produced < n { ended = true }
            }
            if produced < n {
                (left + done + produced).update(repeating: 0, count: n - produced)
                (right + done + produced).update(repeating: 0, count: n - produced)
            }
            done += n
            if !paused {
                snapshot(stamp: max(1, hostTime &+ UInt64(Double(done) * ticksPerFrame)))
            }
        }
        publish(blocking: false)
    }

    private func applyCommands() {
        let n = shared.commands.withLockIfAvailable { $0.drain(into: pending) } ?? 0
        guard n > 0 else { return }
        for i in 0..<n {
            switch (pending + i).move() {
            case .seekSeconds(let s): renderer.seek(toSeconds: s); ended = false
            case .seekOrderRow(let o, let r): renderer.seek(order: o, row: r); ended = false
            case .selectSubsong(let s): renderer.selectSubsong(s); ended = false
            case .repeatCount(let c): renderer.setRepeatCount(c)
            case .renderParameter(let p): renderer.setRenderParameter(p)
            case .control(let c): renderer.setControl(c)
            case .paused(let p):
                if p != paused {
                    paused = p
                    // Record the pause so readers see it.
                    snapshot(stamp: nil)
                }
            }
        }
    }

    /// Stage a snapshot of the module's current state. `stamp: nil` reuses
    /// the newest stamp.
    private func snapshot(stamp: UInt64?) {
        let module = renderer.module
        let paused = self.paused, ended = self.ended
        let stamp = stamp ?? lastStamp
        lastStamp = stamp
        staging.append { s, vu, voices in
            s.stamp = stamp
            s.positionSeconds = module.positionSeconds
            s.tempo = module.currentTempo
            s.order = Int32(module.currentOrder)
            s.pattern = Int32(module.currentPattern)
            s.row = Int32(module.currentRow)
            s.speed = Int32(module.currentSpeed)
            s.playingChannels = Int32(module.currentPlayingChannels)
            s.subsong = Int32(module.selectedSubsong)
            s.isPaused = paused
            s.hasEnded = ended
            for c in 0..<vu.count {
                vu[c] = ChannelVU(left: module.channelVULeft(c), right: module.channelVURight(c))
            }
            s.voiceCount = voices.isEmpty ? 0 : Int32(module.voiceStates(into: voices))
        }
    }

    private func publish(blocking: Bool) {
        if blocking {
            shared.snapshots.withLock { staging.drain(into: &$0) }
        } else {
            _ = shared.snapshots.withLockIfAvailable { staging.drain(into: &$0) }
        }
    }
}
