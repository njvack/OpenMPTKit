#if canImport(AVFoundation)
import Synchronization

/// Plays one `Player` at a time, through whichever output the system is using.
/// Safe to use from any thread or actor.
///
/// Audio is rendered 2 seconds ahead and queued with the system, on a task of
/// its own. Keep one output for as long as you play music, and give it a new
/// player for each song.
public final class AudioOutput: Sendable {
    public let sampleRate: Int
    private let settings: Settings
    private let wakeups: AsyncStream<Void>.Continuation

    /// - Parameter sampleRate: Must be the same as the players'. The system
    ///   converts if the hardware runs at a different rate.
    public init(sampleRate: Int = 48_000) {
        self.sampleRate = sampleRate
        let settings = Settings()
        self.settings = settings
        // One wakeup is enough for everything that's waiting.
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        wakeups = continuation
        Task.detached(priority: .userInitiated) {
            await Self.run(settings: settings, sampleRate: sampleRate, stream: stream, wakeups: continuation)
        }
    }

    deinit {
        wakeups.finish()
    }

    /// 0...1. Applied after everything else, so it doesn't wait for a row.
    public var volume: Float {
        get { settings.volume.withLock { $0 } }
        set {
            settings.volume.withLock { $0 = newValue }
            wakeups.yield()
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
        let wakeups = wakeups
        player.shared.setWake { wakeups.yield() }
    }
}

// MARK: - Private

/// What the output's task picks up when it wakes.
private final class Settings: Sendable {
    let volume = Mutex<Float>(1)
    let next = Mutex<CoreBox?>(nil)
}

private extension AudioOutput {
    /// How often to fill the queue while playing.
    static let interval = Duration.milliseconds(250)

    static func run(
        settings: Settings, sampleRate: Int, stream: AsyncStream<Void>, wakeups: AsyncStream<Void>.Continuation
    ) async {
        let sink = SampleBufferSink(sampleRate: sampleRate)
        let feeder = Feeder(sink: sink, sampleRate: sampleRate)
        var timer: Task<Void, Never>?
        for await _ in stream {
            timer?.cancel()
            sink.volume = settings.volume.withLock { $0 }
            if let next = settings.next.withLock({ $0.take() }) {
                feeder.setCore(next.value)
            }
            await feeder.update()
            if feeder.isPlaying {
                timer = Task {
                    try? await Task.sleep(for: interval)
                    if !Task.isCancelled {
                        wakeups.yield()
                    }
                }
            }
        }
        timer?.cancel()
        feeder.setCore(nil)
    }
}
#endif
