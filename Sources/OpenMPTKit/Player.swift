#if canImport(AVFoundation)
import AVFoundation
import Foundation
import Synchronization

/// Real-time playback of a module through `AVAudioEngine`, safe to use from
/// any thread or actor.
///
/// Three ways in, one per kind of caller:
///
/// - **Audio** pulls from the source node you attach to your engine.
/// - **UI** polls `state` whenever it draws: it returns what is audible
///   right now, latency-compensated and extrapolated within the tick.
/// - **App logic** reads `events`: rows, seeks, pause/resume, end of song,
///   each delivered when it becomes audible. Nothing is dropped.
///
/// ```swift
/// let player = try Player(url: songURL)
/// let engine = AVAudioEngine()
/// try player.attach(to: engine)
/// try engine.start()
///
/// // UI, e.g. in a TimelineView or display-link tick:
/// let s = player.state
///
/// // App logic:
/// for await event in player.events { … }
/// ```
///
/// Control calls are queued and take effect at the next render callback.
/// Nothing you call ever blocks the audio thread, and no consumer code runs
/// on it.
public final class Player: Sendable {
    /// Thread-safe metadata and pattern data for the loaded module.
    public let info: ModuleInfo
    public let sampleRate: Int
    private let shared: PlayerShared
    private let core: CoreBox
    private let nodeVended = Atomic<Bool>(false)
    private let pump: Task<Void, Never>

    /// - Parameters:
    ///   - sampleRate: Rate libopenmpt renders at. The engine converts if
    ///     the output runs at a different rate.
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
        core = CoreBox(RealtimeCore(
            renderer: renderer, shared: shared, loop: timeline?.loopSection, onlyEnd: timeline?.onlyEnd
        ))
        pump = Task.detached(priority: .userInitiated) { [shared] in
            await shared.runEventPump(now: HostClock.now)
        }
    }

    deinit {
        pump.cancel()
        shared.finishSubscribers()
    }

    // MARK: - Audio graph

    /// Stereo, non-interleaved Float32 at `sampleRate`.
    public var format: AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 2)!
    }

    /// Create the source node that renders this player. Call once; a
    /// player drives exactly one node.
    public func makeSourceNode() -> AVAudioSourceNode {
        let (exchanged, _) = nodeVended.compareExchange(expected: false, desired: true, ordering: .relaxed)
        precondition(exchanged, "Player.makeSourceNode() may only be called once")

        let core = self.core
        let ticksPerFrame = HostClock.ticksPerSecond / Double(sampleRate)
        return AVAudioSourceNode(format: format) { _, timestamp, frameCount, audioBufferList in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let l = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = abl[1].mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }
            let ts = timestamp.pointee
            let hostTime = ts.mFlags.contains(.hostTimeValid) ? ts.mHostTime : HostClock.now()
            core.value.render(left: l, right: r, frames: Int(frameCount), hostTime: hostTime, ticksPerFrame: ticksPerFrame)
            return noErr
        }
    }

    /// Attach a source node to `engine` and connect it to `destination`
    /// (default: the main mixer). Also picks up the output's presentation
    /// latency. Throws if the engine can't make the connection.
    @discardableResult
    public func attach(to engine: AVAudioEngine, connectingTo destination: AVAudioNode? = nil) throws -> AVAudioSourceNode {
        let node = makeSourceNode()
        engine.attach(node)
        do {
            try engine.connectNode(node, to: destination ?? engine.mainMixerNode, format: format)
        } catch {
            engine.detach(node)
            throw error
        }
        updatePresentationLatency(from: engine)
        return node
    }

    // MARK: - Latency

    /// Re-read the output latency, e.g. after the output device changes
    /// (`AVAudioEngineConfigurationChange`).
    public func updatePresentationLatency(from engine: AVAudioEngine) {
        setPresentationLatency(engine.outputNode.presentationLatency)
    }

    /// Time from render to audible output, in seconds, as the output
    /// reports it. State and event timing use it, and the tick history is
    /// resized to cover it.
    public func setPresentationLatency(_ seconds: TimeInterval) {
        shared.setLatency(reported: seconds)
    }

    /// A user calibration added to the reported latency, in seconds
    /// (negative values allowed). Reported latencies, especially over
    /// Bluetooth, can be off; expose this as an A/V sync setting.
    public func setLatencyAdjustment(_ seconds: TimeInterval) {
        shared.setLatency(adjustment: seconds)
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
    /// Resume after `pause()`, or start again after `stop()`.
    public func resume() { shared.send(.paused(false)) }
    /// Pause and rewind to the start.
    public func stop() { shared.send(.stop) }

    // MARK: - State and events

    /// What is audible right now: latency-compensated, with the playhead and
    /// voice positions extrapolated within the current tick. Cheap enough to
    /// call every display frame; don't call it when nothing is on screen.
    public var state: PlaybackState { shared.state(atHostTime: HostClock.now()) }

    /// The most frames `recentOutput(frames:)` can return.
    public static let maxRecentOutputFrames = PlayerShared.maxOutputWindow

    /// The last `frames` frames of audio you have heard, oldest first, for an
    /// oscilloscope or a spectrum. Latency-compensated like `state`, so it
    /// lines up with the pattern view. Silent while nothing is playing.
    ///
    /// This is the player's own output at `sampleRate`, before any volume or
    /// effects in the audio engine. Safe from any thread, and cheap enough to
    /// call every display frame.
    ///
    /// - Precondition: `frames` is in `1...maxRecentOutputFrames`.
    public func recentOutput(frames: Int) -> StereoAudio {
        precondition(
            (1...Self.maxRecentOutputFrames).contains(frames),
            "frames \(frames) out of range 1...\(Self.maxRecentOutputFrames)"
        )
        return shared.audio(atHostTime: HostClock.now(), frames: frames)
    }

    /// Events for app logic, in order, each delivered when it becomes
    /// audible. Each access returns a new stream; every stream receives
    /// every event from the time it was created. Streams buffer without
    /// limit, so nothing is dropped if you're slow to read.
    public var events: AsyncStream<PlaybackEvent> { shared.subscribe() }
}

/// Carries the render-thread core into the render block. Only the render
/// block dereferences it, so it is never accessed concurrently.
private final class CoreBox: @unchecked Sendable {
    let value: RealtimeCore
    init(_ value: RealtimeCore) { self.value = value }
}
#endif
