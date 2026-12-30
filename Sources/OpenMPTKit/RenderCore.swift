import Clibopenmpt
import Synchronization

// Internals shared by `Player` and the `Feeder` that renders it.
//
// Audio is rendered ahead of time, so everything is stamped with the frame at
// which it will be heard, counted on the output's own timeline. Nothing here
// runs on a real-time thread; that one belongs to the system.
//
// Threading model:
//  - Control calls (seek, pause, ...) append a `Command` under a mutex and
//    wake the output's task, which owns the `Feeder` and the `RenderCore`.
//  - That task renders, and records one snapshot per tick, plus events (rows,
//    seeks, ...), some time before they are heard. If the user changes
//    something, it takes back what hasn't been heard and renders it again.
//  - Readers copy the snapshot for the frame being heard now, and extrapolate
//    within the tick. An event pump task delivers each event when its frame
//    is heard.

// MARK: - Commands

enum Command: Sendable {
    case seekSeconds(Double)
    case seekOrderRow(order: Int, row: Int)
    case selectSubsong(Int, loop: LoopSection?, onlyEnd: Double?)
    case looping(Looping)
    case renderParameter(Module.RenderParameter)
    case control(Module.Control)
    case mutedChannels(ChannelMask)
    case paused(Bool)
    case stop
}

/// A set of pattern channels.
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

// MARK: - Events

/// An event, and when it is heard.
struct RawEvent: Sendable {
    enum Kind: UInt8, Sendable { case started, paused, resumed, stopped, seeked, row, subsong, ended }
    var frame: Int64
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

// MARK: - Snapshots

/// Trivial (POD) part of a snapshot; VU levels and voices live in parallel
/// buffers.
struct Snapshot {
    /// The frame at which this state starts.
    var start: Int64 = 0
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
    var hasEnded = false
}

/// A row that has been rendered: when it is heard, and where it is in the song.
struct RowStart {
    var frame: Int64
    var positionSeconds: Double
    var order: Int
    var row: Int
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

    /// Whether appending would overwrite the state at `frame` or a later one.
    func isFull(keeping frame: Int64) -> Bool {
        count == capacity && (capacity == 1 || slots[slotIndex(age: count - 2)].start > frame)
    }

    /// The same snapshots, with room for twice as many.
    func enlarged() -> SnapshotRing {
        var larger = SnapshotRing(capacity: 2 * capacity, channels: channels, voicesPerSlot: voicesPerSlot)
        for age in stride(from: count - 1, through: 0, by: -1) {
            let i = slotIndex(age: age)
            larger.append { snapshot, vu, voices in
                snapshot = slots[i]
                _ = vu.update(from: vuBuffer(i))
                _ = voices.update(from: voiceBuffer(i))
            }
        }
        return larger
    }

    /// Forget every snapshot that starts after `frame`.
    mutating func removeAll(after frame: Int64) {
        while count > 0, slots[slotIndex(age: 0)].start > frame {
            next = (next - 1 + capacity) % capacity
            count -= 1
        }
    }

    /// The first row that starts at `frame` or later.
    func rowStart(atOrAfter frame: Int64) -> RowStart? {
        for age in stride(from: count - 1, through: 0, by: -1) {
            let s = slots[slotIndex(age: age)]
            // A tick's snapshot is taken one frame into it.
            if s.start > frame, s.tick == 0, s.frames > 0, !s.hasEnded {
                return RowStart(
                    frame: s.start - 1, positionSeconds: s.positionSeconds, order: Int(s.order), row: Int(s.row)
                )
            }
        }
        return nil
    }

    /// The state at `frame`: the newest snapshot that started
    /// at or before it (the oldest kept if all are later), extrapolated by
    /// the time since it started, up to its length. Nil if empty.
    /// Allocates (reader side only).
    func state(at frame: Int64, sampleRate: Int) -> PlaybackState? {
        guard count > 0 else { return nil }
        var chosen = slotIndex(age: count - 1)
        for age in 0..<count {
            let i = slotIndex(age: age)
            if slots[i].start <= frame { chosen = i; break }
        }
        let s = slots[chosen]

        var elapsedFrames = 0.0
        if s.frames > 0, !s.hasEnded, frame > s.start {
            elapsedFrames = min(Double(frame - s.start), Double(s.frames))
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
            isPaused: false,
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

/// Which frame of the output's timeline is being heard now. Stands still while
/// the output is paused.
protocol PlaybackClock: Sendable {
    var frame: Int64 { get }
}

/// The clock of a player that isn't on an output.
struct StoppedClock: PlaybackClock {
    var frame: Int64 = 0
}

/// The thread-safe half of a player: everything that both the output's task
/// and other threads touch.
final class PlayerShared: Sendable {
    /// Frames rendered at a time.
    static let chunkFrames = 2400
    /// Longest stretch of recent output a reader can ask for.
    static let maxOutputWindow = 8192

    let snapshots: Mutex<SnapshotRing>
    let output: Mutex<OutputHistory>
    private let isPaused = Atomic<Bool>(true)
    let channels: Int
    let voicesPerSlot: Int
    let sampleRate: Int
    private let commands = Mutex<[Command]>([])
    /// In the order they are heard.
    private let events = Mutex<[RawEvent]>([])
    private let clock = Mutex<any PlaybackClock>(StoppedClock())
    /// Tells the output that there are commands.
    private let wake = Mutex<(@Sendable () -> Void)?>(nil)
    private let subscribers = Mutex<(next: Int, continuations: [Int: AsyncStream<PlaybackEvent>.Continuation])>((0, [:]))

    init(channels: Int, voicesPerSlot: Int, sampleRate: Int) {
        self.channels = channels
        self.voicesPerSlot = voicesPerSlot
        self.sampleRate = sampleRate
        // These grow as the system asks for more.
        snapshots = Mutex(SnapshotRing(capacity: 128, channels: channels, voicesPerSlot: voicesPerSlot))
        output = Mutex(OutputHistory(capacity: 2 * sampleRate))
    }

    // MARK: Output

    /// The frame being heard now.
    var frame: Int64 { clock.withLock { $0 }.frame }

    func attach(to clock: any PlaybackClock) {
        self.clock.withLock { $0 = clock }
    }

    func setWake(_ wake: (@Sendable () -> Void)?) {
        self.wake.withLock { $0 = wake }
        wake?()
    }

    // MARK: Recording

    func record(
        _ fill: (inout Snapshot, UnsafeMutableBufferPointer<ChannelVU>, UnsafeMutableBufferPointer<openmpt_voice_state>) -> Void
    ) {
        let now = frame
        snapshots.withLock { ring in
            if ring.isFull(keeping: now) {
                ring = ring.enlarged()
            }
            ring.append(fill)
        }
    }

    func record(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int, at frame: Int64) {
        // Keep what isn't heard yet, and what a scope may ask for.
        let first = self.frame - Int64(Self.maxOutputWindow)
        output.withLock { output in
            while Int(frame + Int64(frames) - first) > output.capacity {
                output = output.enlarged()
            }
            output.append(left: left, right: right, frames: frames, at: frame)
        }
    }

    // MARK: Commands

    func send(_ command: Command) {
        commands.withLock { $0.append(command) }
        wake.withLock { $0 }?()
    }

    func takeCommands() -> [Command] {
        commands.withLock { commands in
            defer { commands.removeAll(keepingCapacity: true) }
            return commands
        }
    }

    // MARK: State

    func setPaused(_ paused: Bool) { isPaused.store(paused, ordering: .relaxed) }

    func rowStart(atOrAfter frame: Int64) -> RowStart? {
        snapshots.withLock { $0.rowStart(atOrAfter: frame) }
    }

    /// The state at `frame`.
    func state(at frame: Int64) -> PlaybackState {
        // The ring always holds at least the initial snapshot.
        var state = snapshots.withLock { $0.state(at: frame, sampleRate: sampleRate) }!
        state.isPaused = isPaused.load(ordering: .relaxed)
        return state
    }

    /// The last `frames` frames heard at `frame`. Silent while paused.
    func audio(at frame: Int64, frames: Int) -> StereoAudio {
        guard !isPaused.load(ordering: .relaxed) else {
            return StereoAudio(left: Array(repeating: 0, count: frames), right: Array(repeating: 0, count: frames))
        }
        return output.withLock { $0.audio(from: frame - Int64(frames), frames: frames) }
    }

    /// Forgets everything rendered for after `frame`, because something else
    /// will be heard instead.
    func removeAll(after frame: Int64) {
        snapshots.withLock { $0.removeAll(after: frame) }
        output.withLock { $0.removeAll(from: frame) }
        events.withLock { events in
            events.removeSubrange((events.lastIndex { $0.frame <= frame }.map { $0 + 1 } ?? 0)...)
        }
    }

    // MARK: Events

    func emit(_ event: RawEvent) {
        events.withLock { events in
            // Pausing happens now, before rows that are already rendered.
            let index = events.lastIndex { $0.frame <= event.frame }.map { $0 + 1 } ?? 0
            events.insert(event, at: index)
        }
    }

    /// The events up to and including `frame` that haven't been taken yet.
    func takeEvents(upTo frame: Int64) -> [PlaybackEvent] {
        events.withLock { events in
            let count = events.firstIndex { $0.frame > frame } ?? events.count
            defer { events.removeFirst(count) }
            return events.prefix(count).map(\.event)
        }
    }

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

    /// Deliver events as they are heard, until cancelled.
    func runEventPump(interval: Duration = .milliseconds(5)) async {
        while !Task.isCancelled {
            for event in takeEvents(upTo: frame) {
                let targets = subscribers.withLock { Array($0.continuations.values) }
                for continuation in targets {
                    continuation.yield(event)
                }
            }
            try? await Task.sleep(for: interval)
        }
    }
}

// MARK: - Render core

/// Renders a song, and records what will be heard when. Not Sendable:
/// `Player` hands it to the output's task through an unchecked box, and
/// nothing else touches it.
final class RenderCore {
    let renderer: Renderer
    let shared: PlayerShared
    private var ended = false
    private var started = false
    private var lastOrder: Int32 = -1
    private var lastRow: Int32 = -1
    private var looper: Looper

    init(renderer: Renderer, shared: PlayerShared, loop: LoopSection? = nil, onlyEnd: Double? = nil) {
        self.renderer = renderer
        self.shared = shared
        looper = Looper(section: loop, onlyEnd: onlyEnd, sampleRate: renderer.sampleRate)
        looper.arm(renderer.module)
        // Readers always need a state to read.
        snapshot(at: 0, frames: 0)
    }

    /// Render `frames` frames, the first of which is heard at `frame`. Silent
    /// once the song has ended.
    func render(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frames: Int,
        at frame: Int64
    ) {
        var done = 0
        while done < frames {
            let now = frame + Int64(done)
            if !ended, looper.isFinished {
                end(at: now)
            }
            if ended {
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
                end(at: now + Int64(produced))
            } else if startsTick && !renderer.module.tickState.isFading {
                tickStarted(at: now + 1)
            }
            done += n
        }
        shared.record(left: left, right: right, frames: frames, at: frame)
    }

    /// Carries out a command that changes the song's position or its sound,
    /// from `frame` on. Pausing is up to the output.
    func apply(_ command: Command, at frame: Int64) {
        let module = renderer.module
        switch command {
        case .seekSeconds(let seconds):
            looper.seek(module, toSeconds: seconds)
            didSeek(at: frame)
        case .seekOrderRow(let order, let row):
            renderer.seek(order: order, row: row)
            looper.restart(module)
            didSeek(at: frame)
        case .selectSubsong(let subsong, let loop, let onlyEnd):
            renderer.selectSubsong(subsong)
            looper.section = loop
            looper.onlyEnd = onlyEnd
            looper.restart(module)
            didJump(at: frame)
            shared.emit(RawEvent(frame: frame, kind: .subsong, a: Int32(module.selectedSubsong)))
        case .stop:
            looper.seek(module, toSeconds: 0)
            started = false  // the next tick emits .started
            didJump(at: frame)
            shared.emit(RawEvent(frame: frame, kind: .stopped))
        case .looping(let looping):
            looper.looping = looping
            looper.arm(module)
        case .renderParameter(let parameter):
            renderer.setRenderParameter(parameter)
        case .control(let control):
            renderer.setControl(control)
        case .mutedChannels(let muted):
            for channel in 0..<renderer.numChannels {
                renderer.setMuted(muted.contains(channel), channel: channel)
            }
        case .paused:
            break
        }
    }

    /// Goes back to a row that was rendered before, to render it differently.
    func goBack(to row: RowStart) {
        looper.seek(renderer.module, to: row)
        ended = false
        lastOrder = -1
        lastRow = -1
    }

    private func tickStarted(at frame: Int64) {
        if !started {
            started = true
            shared.emit(RawEvent(frame: frame, kind: .started))
        }
        let t = renderer.module.tickState
        // The snapshot is taken one frame into the tick; it lasts the rest.
        snapshot(at: frame, frames: max(0, t.framesPerTick - 1))

        let m = renderer.module
        let order = Int32(m.currentOrder), row = Int32(m.currentRow)
        if t.tick == 0 || order != lastOrder || row != lastRow {
            shared.emit(RawEvent(frame: frame, kind: .row, a: order, b: Int32(m.currentPattern), c: row))
        }
        lastOrder = order
        lastRow = row
    }

    private func end(at frame: Int64) {
        ended = true
        snapshot(at: frame, frames: 0)
        shared.emit(RawEvent(frame: frame, kind: .ended))
    }

    private func didJump(at frame: Int64) {
        ended = false
        lastOrder = -1
        lastRow = -1
        // Shows the new position right away. It lasts until the next tick's
        // snapshot, so it is not extrapolated.
        snapshot(at: frame, frames: 0)
    }

    private func didSeek(at frame: Int64) {
        didJump(at: frame)
        let m = renderer.module
        shared.emit(RawEvent(frame: frame, kind: .seeked, a: Int32(m.currentOrder), b: Int32(m.currentRow),
                             seconds: m.positionSeconds + looper.positionOffset))
    }

    /// Record the module's current state.
    private func snapshot(at frame: Int64, frames: Int) {
        let module = renderer.module
        let tick = module.tickState
        let ended = self.ended
        let positionSeconds = module.positionSeconds + looper.positionOffset
        let gain = looper.gain
        shared.record { s, vu, voices in
            s.start = frame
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
            s.hasEnded = ended
            for c in 0..<vu.count {
                vu[c] = ChannelVU(left: module.channelVULeft(c) * gain, right: module.channelVURight(c) * gain)
            }
            s.voiceCount = voices.isEmpty ? 0 : Int32(module.voiceStates(into: voices))
        }
    }
}
