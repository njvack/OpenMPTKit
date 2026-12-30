#if canImport(AVFoundation)
import Synchronization

/// Plays one `Player` at a time, through whichever output the system is using.
/// Safe to use from any thread or actor.
///
/// Audio is rendered ahead, on a task of its own, and queued with the system,
/// which decides how much it wants. Keep one output for as long as you play
/// music, and give it a new player for each song.
public final class AudioOutput: Sendable {
    public let sampleRate: Int
    private let settings: Settings
    private let waker: Waker

    /// - Parameter sampleRate: Must be the same as the players'. The system
    ///   converts if the hardware runs at a different rate.
    public init(sampleRate: Int = 48_000) {
        self.sampleRate = sampleRate
        let settings = Settings()
        self.settings = settings
        // One wakeup is enough for everything that's waiting.
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let waker = Waker(wakeups: continuation)
        self.waker = waker
        Task.detached(priority: .userInitiated) {
            await Self.run(settings: settings, sampleRate: sampleRate, stream: stream, interrupter: waker.interrupter)
        }
    }

    deinit {
        waker.finish()
    }

    /// 0...1. Applied after everything else, so it doesn't wait for a row.
    public var volume: Float {
        get { settings.volume.withLock { $0 } }
        set {
            settings.volume.withLock { $0 = newValue }
            waker.wake()
        }
    }

    /// Replaces the current player, if any, which goes quiet. The new one is
    /// at its start, and silent until `resume()` is called on it.
    ///
    /// - Precondition: `player` hasn't been on an output before, and has the
    ///   same sample rate.
    public func setPlayer(_ player: Player) {
        precondition(player.sampleRate == sampleRate, "The player's sample rate must be the output's")
        settings.next.withLock { $0 = player.takeCore() }
        let waker = waker
        player.shared.setWake { waker.wake() }
    }
}

// MARK: - Private

/// What the output's task picks up when it wakes.
private final class Settings: Sendable {
    let volume = Mutex<Float>(1)
    let next = Mutex<CoreBox?>(nil)
}

/// Gets the output's task to look at what has changed, whether it's idle or
/// waiting for the system to want more audio.
private struct Waker: Sendable {
    let wakeups: AsyncStream<Void>.Continuation
    let interrupter = Interrupter()

    func wake() {
        // In this order, or the task could be interrupted just after it woke,
        // and then have nothing to wake it again.
        interrupter.interrupt()
        wakeups.yield()
    }

    func finish() {
        interrupter.finish()
        wakeups.finish()
    }
}

private extension AudioOutput {
    static func run(settings: Settings, sampleRate: Int, stream: AsyncStream<Void>, interrupter: Interrupter) async {
        let sink = SampleBufferSink(sampleRate: sampleRate, interrupter: interrupter)
        let feeder = Feeder(sink: sink, sampleRate: sampleRate)
        for await _ in stream {
            interrupter.reset()
            sink.volume = settings.volume.withLock { $0 }
            if let next = settings.next.withLock({ $0.take() }) {
                feeder.setCore(next.value)
            }
            await feeder.update()
        }
        feeder.setCore(nil)
    }
}
#endif
