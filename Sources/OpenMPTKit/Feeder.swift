/// Where a `Feeder` puts audio: a queue that plays by itself. Everything is
/// placed by frame, on a timeline that only goes forward.
protocol AudioSink: AnyObject {
    /// Says which frame is being heard. Changes only in `reset()`.
    var clock: any PlaybackClock { get }

    func play()
    /// Stops the clock, and keeps what is queued.
    func pause()
    /// Queues audio once the sink wants more. That is how the sink decides how
    /// much is queued.
    func enqueue(_ audio: StereoAudio, at frame: Int64) async -> EnqueueResult
    /// Returns false if it was interrupted.
    func wait(for duration: Duration) async -> Bool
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
    /// There's a command waiting. Nothing was queued.
    case interrupted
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
    /// The most to queue, in seconds. The sink usually wants less, but over
    /// AirPlay it may ask for minutes, which would all have to be remembered,
    /// and rendered again when the sound changes.
    private static let maxSeconds = 30.0
    /// How far ahead a change to the sound takes effect at the earliest, in
    /// seconds. Audio that is about to be heard can't be taken back.
    private static let changeSeconds = 0.1

    private let sink: any AudioSink
    private let sampleRate: Int
    private var core: RenderCore?
    /// The frame after the last one rendered.
    private var end: Int64 = 0
    /// The frame after the last one queued. What is rendered and not queued is
    /// in the player's `OutputHistory`.
    private var queued: Int64 = 0
    /// Whether the user wants to hear something. The sink may still be waiting
    /// for its first audio.
    private(set) var isPlaying = false
    private var isSinkPlaying = false
    /// Whether the player is at the start because it was stopped, or is new.
    private var isStopped = true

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
        newCore?.shared.attach(to: sink.clock)
    }

    /// Carries out waiting commands and keeps the sink filled, until it's
    /// interrupted or there's nothing left to do.
    func update() async {
        repeat {
            // Between chunks, so that dragging a slider doesn't wait for a
            // whole queue that will be thrown away.
            await applyCommands()
        } while await queueChunk()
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
        startSink()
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

    /// Once there's something to hear. The system may wait for more.
    func startSink() {
        if isPlaying, !isSinkPlaying, queued > now {
            sink.play()
            isSinkPlaying = true
        }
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
        queued = end
        core?.shared.removeAll(after: end)
    }

    /// Queues one more chunk. Returns false when it's time to stop.
    func queueChunk() async -> Bool {
        guard let core else {
            return false
        }
        // If we fell behind, what we would have played is too late.
        // The clock keeps going, so look at it once.
        let now = now
        queued = max(queued, now)
        end = max(end, queued)
        guard queued - now < frames(Self.maxSeconds) else {
            return isPlaying ? await sink.wait(for: .milliseconds(250)) : false
        }
        if queued == end {
            render(core)
        }
        let first = queued
        let count = min(Int(end - first), PlayerShared.chunkFrames)
        let audio = core.shared.output.withLock { $0.audio(from: first, frames: count) }
        switch await sink.enqueue(audio, at: first) {
        case .queued:
            queued += Int64(count)
            startSink()
            return true
        case .interrupted:
            return false
        case .lost:
            queueAgain()
            return true
        case .failed:
            sink.reset()
            isSinkPlaying = false
            core.shared.attach(to: sink.clock)
            queued = now
            // Not right away, in case it keeps failing.
            return await sink.wait(for: .milliseconds(250))
        }
    }

    func render(_ core: RenderCore) {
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
        end += Int64(count)
    }

    /// Goes back to the next row and renders from there again, because the sound
    /// has changed. If that row isn't rendered yet, the change is in time.
    func renderAgain() async {
        guard let core, let row = core.shared.rowStart(atOrAfter: now + frames(Self.changeSeconds)) else {
            return
        }
        if queued > row.frame {
            if await sink.flush(from: row.frame) {
                queued = row.frame
            } else {
                queueAgain()
            }
        }
        core.shared.removeAll(after: row.frame)
        core.goBack(to: row)
        end = row.frame
    }

    /// Drops the queue, to fill it again with what is rendered already.
    func queueAgain() {
        pauseSink()
        sink.flush()
        queued = now
    }
}
