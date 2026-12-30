/// Where a `Feeder` puts audio: a queue that plays by itself. Everything is
/// placed by frame, on a timeline that only goes forward.
protocol AudioSink: AnyObject {
    /// Says which frame is being heard. Changes only in `reset()`.
    var clock: any PlaybackClock { get }

    func play()
    /// Stops the clock, and keeps what is queued.
    func pause()
    func enqueue(_ audio: StereoAudio, at frame: Int64) -> EnqueueResult
    /// Drops everything that is queued.
    func flush()
    /// Drops what is queued from `frame` on, without interrupting what comes
    /// before. If it returns false, everything is still queued.
    func flush(from frame: Int64) async -> Bool
    /// Starts over after a failure: empty and paused, at the same frame.
    func reset()
}

enum EnqueueResult {
    case queued
    /// The system dropped some of the queue, for example because the output
    /// device changed.
    case lost
    case failed
}

/// Keeps an `AudioSink` filled with a player's audio, and carries out the
/// player's commands. Not Sendable: one task owns it.
///
/// Rendering runs ahead of what is heard, so the song's position here is in
/// the future. Pausing stops the sink. A seek drops the queue and starts again
/// at the frame being heard. A change to the sound goes back to the next row
/// and renders it again from there, so that the join falls where new notes
/// start.
final class Feeder {
    /// How much to have queued before starting to play, in seconds.
    private static let startSeconds = 0.1
    /// How far ahead a change to the sound takes effect at the earliest, in
    /// seconds. Audio that is about to be heard can't be taken back.
    private static let changeSeconds = 0.1

    private let sink: any AudioSink
    private let sampleRate: Int
    private var core: RenderCore?
    /// The frame after the last one queued.
    private var end: Int64 = 0
    /// Whether the user wants to hear something. The sink may still be waiting
    /// for its first audio.
    private(set) var isPlaying = false
    private var isSinkPlaying = false
    /// Whether the player is at the start because it was stopped, or is new.
    private var isStopped = true
    private var hasLostAudio = false

    init(sink: any AudioSink, sampleRate: Int) {
        self.sink = sink
        self.sampleRate = sampleRate
    }

    /// Replaces the player. The new one is paused until it's told to resume.
    func setCore(_ newCore: RenderCore?) {
        dropQueue()
        // It has had its last word, so its clock can stop.
        core?.shared.attach(to: StoppedClock(frame: end))
        core?.shared.setPaused(true)
        core = newCore
        isPlaying = false
        isStopped = true
        hasLostAudio = false
        newCore?.shared.attach(to: sink.clock)
    }

    /// Carries out waiting commands and fills the sink. Call after a command,
    /// and well within `PlayerShared.lookAhead` while playing.
    func update() async {
        if hasLostAudio {
            replay()
        }
        repeat {
            // Between chunks, so that dragging a slider doesn't wait for a
            // whole queue that will be thrown away.
            await applyCommands()
        } while renderChunk()
    }
}

// MARK: - Private

private extension Feeder {
    var now: Int64 { sink.clock.frame }

    func frames(_ seconds: Double) -> Int64 { Int64(seconds * Double(sampleRate)) }

    func applyCommands() async {
        guard let core else {
            return
        }
        var soundChanged = false
        for command in core.shared.takeCommands() {
            switch command {
            case .paused(true):
                pause()
            case .paused(false):
                resume()
            case .stop:
                guard !isStopped else {
                    continue
                }
                isPlaying = false
                core.shared.setPaused(true)
                dropQueue()
                core.apply(command, at: end)
                isStopped = true
            case .seekSeconds, .seekOrderRow, .selectSubsong:
                dropQueue()
                core.apply(command, at: end)
            case .looping, .renderParameter, .control, .mutedChannels:
                core.apply(command, at: end)
                soundChanged = true
            }
        }
        if soundChanged {
            await renderAgain()
        }
        startIfReady()
    }

    func pause() {
        guard isPlaying, let core else {
            return
        }
        isPlaying = false
        pauseSink()
        core.shared.setPaused(true)
        core.shared.emit(RawEvent(frame: now, kind: .paused))
    }

    func resume() {
        guard !isPlaying, let core else {
            return
        }
        isPlaying = true
        core.shared.setPaused(false)
        if isStopped {
            isStopped = false  // the first tick emits .started
        } else {
            core.shared.emit(RawEvent(frame: now, kind: .resumed))
        }
    }

    func startIfReady() {
        guard isPlaying, !isSinkPlaying, end - now >= frames(Self.startSeconds) else {
            return
        }
        sink.play()
        isSinkPlaying = true
    }

    func pauseSink() {
        if isSinkPlaying {
            sink.pause()
            isSinkPlaying = false
        }
    }

    /// Forgets everything that hasn't been heard. The sink stays paused until
    /// there's something new to play.
    func dropQueue() {
        pauseSink()
        sink.flush()
        end = now
        core?.shared.removeAll(after: end)
    }

    /// Queues one more chunk. Returns false if there's enough.
    func renderChunk() -> Bool {
        guard let core else {
            return false
        }
        // If we fell behind, what we would have played is too late.
        end = max(end, now)
        guard end - now < frames(PlayerShared.lookAhead) else {
            return false
        }
        let count = PlayerShared.chunkFrames
        var left = [Float](repeating: 0, count: count)
        var right = left
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                if let l = l.baseAddress, let r = r.baseAddress {
                    core.render(left: l, right: r, frames: count, at: end)
                }
            }
        }
        let result = sink.enqueue(StereoAudio(left: left, right: right), at: end)
        end += Int64(count)
        switch result {
        case .queued:
            break
        case .lost:
            replay()
        case .failed:
            sink.reset()
            isSinkPlaying = false
            core.shared.attach(to: sink.clock)
            // Not right away, in case it keeps failing.
            hasLostAudio = true
            return false
        }
        startIfReady()
        return true
    }

    /// Renders what is queued again, from the next row on, because the sound
    /// has changed. If that row isn't rendered yet, the change is in time.
    func renderAgain() async {
        guard let core, let row = core.shared.rowStart(atOrAfter: now + frames(Self.changeSeconds)) else {
            return
        }
        if await sink.flush(from: row.frame) == false {
            replay(upTo: row.frame)
        }
        core.shared.removeAll(after: row.frame)
        core.goBack(to: row)
        end = row.frame
    }

    /// Queues audio again that was rendered before, from what is heard now up
    /// to `last`, or to the end.
    func replay(upTo last: Int64? = nil) {
        guard let core else {
            return
        }
        hasLostAudio = false
        pauseSink()
        sink.flush()
        let first = now
        let count = Int((last ?? end) - first)
        guard count > 0 else {
            return
        }
        let audio = core.shared.output.withLock { $0.audio(from: first, frames: count) }
        if case .queued = sink.enqueue(audio, at: first) {
            startIfReady()
        } else {
            hasLostAudio = true
        }
    }
}
