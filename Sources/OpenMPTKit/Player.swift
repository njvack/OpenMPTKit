import Foundation
import Synchronization

/// Plays a module on an ``AudioOutput``. Safe to use from any thread or actor.
///
/// Three ways in, one per kind of caller:
///
/// - **Audio**: the output you give the player to renders it, 2 seconds ahead
///   of what is heard.
/// - **UI** polls `state` whenever it draws: it returns what is audible
///   right now, extrapolated within the tick.
/// - **App logic** reads `events`: rows, seeks, pause/resume, end of song,
///   each delivered when it becomes audible. Nothing is dropped.
///
/// ```swift
/// let player = try Player(url: songURL)
/// let output = AudioOutput()
/// output.setPlayer(player)
/// player.resume()
///
/// // UI, e.g. in a TimelineView or display-link tick:
/// let s = player.state
///
/// // App logic:
/// for await event in player.events { … }
/// ```
///
/// Control calls return right away. Pausing, seeking and changing subsong are
/// heard as soon as the output can manage. A change to the sound or to looping
/// is heard from the next row, about 0.1 seconds later at the earliest.
public final class Player: Sendable {
    /// Thread-safe metadata and pattern data for the loaded module.
    public let info: ModuleInfo
    public let sampleRate: Int
    let shared: PlayerShared
    private let core: CoreBox
    private let isCoreTaken = Atomic<Bool>(false)
    private let pump: Task<Void, Never>

    /// - Parameters:
    ///   - sampleRate: Rate libopenmpt renders at. Must be the same as the
    ///     output's.
    ///   - backgroundVoices: How many active NNA background voices to
    ///     capture per tick, on top of one voice per pattern channel. Pass
    ///     `nil` to disable voice capture entirely.
    public convenience init(url: URL, sampleRate: Int = 48_000, backgroundVoices: Int? = 64) throws {
        try self.init(data: try Data(contentsOf: url), sampleRate: sampleRate, backgroundVoices: backgroundVoices)
    }

    public init(data: Data, sampleRate: Int = 48_000, backgroundVoices: Int? = 64) throws {
        info = try ModuleInfo(data: data)
        self.sampleRate = sampleRate
        let renderer = Renderer(module: try Module(data: data), sampleRate: sampleRate)
        let voicesPerSlot = backgroundVoices.map {
            min(renderer.numChannels + max(0, $0), renderer.module.maxVoices)
        } ?? 0
        let shared = PlayerShared(channels: renderer.numChannels, voicesPerSlot: voicesPerSlot, sampleRate: sampleRate)
        self.shared = shared
        let timeline = info.timeline()
        core = CoreBox(RenderCore(
            renderer: renderer, shared: shared, loop: timeline?.loopSection, onlyEnd: timeline?.onlyEnd
        ))
        pump = Task.detached(priority: .userInitiated) { [shared] in
            await shared.runEventPump()
        }
    }

    deinit {
        pump.cancel()
        shared.finishSubscribers()
    }

    /// Hands over the part that renders. Call once; a player only ever plays
    /// on one output.
    func takeCore() -> CoreBox {
        let (exchanged, _) = isCoreTaken.compareExchange(expected: false, desired: true, ordering: .relaxed)
        precondition(exchanged, "A player can only be set on an output once")
        return core
    }

    // MARK: - Control

    /// Seek to a time counted from the start of the song. Times after the
    /// first time through land in a repeat or in the fade, as
    /// `setLooping(_:)` has them.
    public func seek(toSeconds seconds: Double) { shared.send(.seekSeconds(seconds)) }
    /// Seek to a position in the first time through the song. The song then
    /// has all of its repeats ahead of it.
    public func seek(order: Int, row: Int = 0) { shared.send(.seekOrderRow(order: order, row: row)) }
    /// Go to the start of a subsong. From then on, times count from there.
    /// Doesn't resume a paused player, but `.subsongChanged` arrives either way.
    ///
    /// `-1` plays all subsongs consecutively, which needs looping to be
    /// `.once` to get past the first. Works out where the subsong
    /// loops on the calling thread, which takes a few milliseconds.
    public func selectSubsong(_ subsong: Int) {
        let isSingle = (0..<info.numSubsongs).contains(subsong)
        let timeline = isSingle ? info.timeline(subsong: subsong) : nil
        shared.send(.selectSubsong(subsong, loop: timeline?.loopSection, onlyEnd: timeline?.onlyEnd))
    }
    /// What to do at the song's loop point. The default is `.once`. Can be
    /// changed while playing: a song that has already repeated more often
    /// than the new setting asks for ends, or starts to fade, the next time
    /// it gets to its loop point.
    public func setLooping(_ looping: Looping) { shared.send(.looping(looping)) }
    public func setRenderParameter(_ parameter: Module.RenderParameter) { shared.send(.renderParameter(parameter)) }
    public func setControl(_ control: Module.Control) { shared.send(.control(control)) }
    /// Silence these pattern channels, 0-based, and let all others sound. To
    /// solo a channel, mute every other one.
    ///
    /// Muted channels keep playing unheard, so the song itself doesn't
    /// change and they come back in the right place. Their VU levels are 0
    /// and their voices have `VoiceState.Flags.muted`. Channels that the file
    /// mutes stay silent either way.
    ///
    /// - Precondition: every channel is in `0..<info.numChannels`.
    public func setMutedChannels(_ channels: Set<Int>) {
        for channel in channels {
            precondition(
                (0..<info.numChannels).contains(channel),
                "channel \(channel) out of range 0..<\(info.numChannels)"
            )
        }
        shared.send(.mutedChannels(ChannelMask(channels)))
    }
    public func pause() { shared.send(.paused(true)) }
    /// Start playing: a new player, or after `pause()` or `stop()`.
    public func resume() { shared.send(.paused(false)) }
    /// Pause and rewind to the start.
    public func stop() { shared.send(.stop) }

    // MARK: - State and events

    /// What is audible right now, with the playhead and voice positions
    /// extrapolated within the current tick. Cheap enough to call every
    /// display frame; don't call it when nothing is on screen.
    public var state: PlaybackState { shared.state(at: shared.frame) }

    /// The most frames `recentOutput(frames:)` can return.
    public static let maxRecentOutputFrames = PlayerShared.maxOutputWindow

    /// The last `frames` frames of audio you have heard, oldest first, for an
    /// oscilloscope or a spectrum. Uses the same timing as `state`, so it
    /// lines up with the pattern view. Silent while nothing is playing.
    ///
    /// This is the player's own output at `sampleRate`, before the output's
    /// volume. Safe from any thread, and cheap enough to
    /// call every display frame.
    ///
    /// - Precondition: `frames` is in `1...maxRecentOutputFrames`.
    public func recentOutput(frames: Int) -> StereoAudio {
        precondition(
            (1...Self.maxRecentOutputFrames).contains(frames),
            "frames \(frames) out of range 1...\(Self.maxRecentOutputFrames)"
        )
        return shared.audio(at: shared.frame, frames: frames)
    }

    /// Events for app logic, in order, each delivered when it becomes
    /// audible. Each access returns a new stream; every stream receives
    /// every event from the time it was created. Streams buffer without
    /// limit, so nothing is dropped if you're slow to read.
    public var events: AsyncStream<PlaybackEvent> { shared.subscribe() }
}

/// Carries the render core to the output's task. `Player.takeCore()` gives it
/// out once, so it is never accessed concurrently.
final class CoreBox: @unchecked Sendable {
    let value: RenderCore
    init(_ value: RenderCore) { self.value = value }
}
