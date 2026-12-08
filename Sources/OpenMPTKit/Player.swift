#if canImport(AVFoundation)
import AVFoundation
import Foundation
import Synchronization

/// Real-time playback of a module through `AVAudioEngine`, safe to use from
/// any thread or actor.
///
/// You own the engine; the player supplies a source node:
///
/// ```swift
/// let player = try Player(url: songURL)
/// let engine = AVAudioEngine()
/// player.attach(to: engine)          // or engine.attach(player.makeSourceNode())
/// try engine.start()
///
/// player.seek(order: 3)
/// let state = player.state(atMediaTime: link.targetTimestamp)
/// ```
///
/// Control calls are queued and applied at the start of the next render
/// callback. State is published from the render thread as timestamped
/// snapshots; `state(at…)` returns the one audible at a given time,
/// compensating for output latency. Nothing you call ever blocks the audio
/// thread, and no consumer code runs on it.
public final class Player: Sendable {
    /// Thread-safe metadata and pattern data for the loaded module.
    public let info: ModuleInfo
    public let sampleRate: Int
    private let shared: PlayerShared
    private let core: CoreBox
    private let nodeVended = Atomic<Bool>(false)

    /// - Parameters:
    ///   - sampleRate: Rate libopenmpt renders at. The engine converts if
    ///     the output runs at a different rate.
    ///   - sliceFrames: Granularity of state snapshots. Smaller values give
    ///     finer-grained visuals at slightly higher CPU cost.
    ///   - backgroundVoices: How many active NNA background voices to
    ///     capture per snapshot, on top of one voice per pattern channel.
    ///     Pass `nil` to disable voice capture entirely.
    ///   - history: How far back `state(at…)` can look. Must cover the
    ///     output's presentation latency plus how far in the past you query
    ///     (a display link's target time is in the future, so usually
    ///     latency alone). Queries older than this return the oldest
    ///     snapshot kept.
    public convenience init(
        url: URL,
        sampleRate: Int = 48_000,
        sliceFrames: Int = 256,
        backgroundVoices: Int? = 64,
        history: Duration = .milliseconds(150)
    ) throws {
        try self.init(
            data: try Data(contentsOf: url),
            sampleRate: sampleRate,
            sliceFrames: sliceFrames,
            backgroundVoices: backgroundVoices,
            history: history
        )
    }

    public init(
        data: Data,
        sampleRate: Int = 48_000,
        sliceFrames: Int = 256,
        backgroundVoices: Int? = 64,
        history: Duration = .milliseconds(150)
    ) throws {
        info = try ModuleInfo(data: data)
        self.sampleRate = sampleRate
        let renderer = Renderer(module: try Module(data: data), sampleRate: sampleRate)
        let capacity = PlayerShared.historyCapacity(
            history: history, sampleRate: sampleRate, sliceFrames: sliceFrames)
        let voicesPerSlot = backgroundVoices.map {
            min(renderer.numChannels + max(0, $0), renderer.module.maxVoices)
        } ?? 0
        let shared = PlayerShared(
            channels: renderer.numChannels,
            snapshotCapacity: capacity,
            voicesPerSlot: voicesPerSlot
        )
        self.shared = shared
        core = CoreBox(RealtimeCore(
            renderer: renderer,
            shared: shared,
            sliceFrames: sliceFrames,
            stagingCapacity: PlayerShared.stagingCapacity(sliceFrames: sliceFrames)
        ))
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
    /// latency.
    @discardableResult
    public func attach(to engine: AVAudioEngine, connectingTo destination: AVAudioNode? = nil) -> AVAudioSourceNode {
        let node = makeSourceNode()
        engine.attach(node)
        engine.connect(node, to: destination ?? engine.mainMixerNode, format: format)
        updatePresentationLatency(from: engine)
        return node
    }

    /// Re-read the output latency, e.g. after the output device changes
    /// (`AVAudioEngineConfigurationChange`).
    public func updatePresentationLatency(from engine: AVAudioEngine) {
        setPresentationLatency(engine.outputNode.presentationLatency)
    }

    /// Time from render to audible output, in seconds.
    public func setPresentationLatency(_ seconds: TimeInterval) {
        shared.latencyTicks.store(HostClock.ticks(seconds: seconds), ordering: .relaxed)
    }

    // MARK: - Control

    public func seek(toSeconds seconds: Double) { shared.send(.seekSeconds(seconds)) }
    public func seek(order: Int, row: Int = 0) { shared.send(.seekOrderRow(order: order, row: row)) }
    /// `-1` plays all subsongs consecutively.
    public func selectSubsong(_ subsong: Int) { shared.send(.selectSubsong(subsong)) }
    /// `0` plays once, `-1` loops forever, `n` repeats n times.
    public func setRepeatCount(_ count: Int) { shared.send(.repeatCount(count)) }
    public func setRenderParameter(_ parameter: Module.RenderParameter) { shared.send(.renderParameter(parameter)) }
    public func setControl(_ control: Module.Control) { shared.send(.control(control)) }
    public func pause() { shared.send(.paused(true)) }
    public func resume() { shared.send(.paused(false)) }

    // MARK: - State

    /// The state audible now.
    public var state: PlaybackState { shared.state(atHostTime: HostClock.now()) }

    /// The state audible at a host time (`mach_absolute_time` units, e.g.
    /// `AudioTimeStamp.mHostTime`).
    public func state(atHostTime hostTime: UInt64) -> PlaybackState {
        shared.state(atHostTime: hostTime)
    }

    /// The state audible at a media time in seconds (`CACurrentMediaTime`
    /// units, e.g. `CADisplayLink.targetTimestamp`).
    public func state(atMediaTime seconds: Double) -> PlaybackState {
        shared.state(atHostTime: HostClock.ticks(seconds: seconds))
    }

    /// Row changes and end of song, as they become audible. Delivered from
    /// a background task polling at `pollInterval`, never from the audio
    /// thread.
    public func events(pollInterval: Duration = .milliseconds(5)) -> AsyncStream<PlaybackEvent> {
        shared.events(pollInterval: pollInterval, now: HostClock.now)
    }
}

/// Carries the render-thread core into the render block. Only the render
/// block dereferences it, so it is never accessed concurrently.
private final class CoreBox: @unchecked Sendable {
    let value: RealtimeCore
    init(_ value: RealtimeCore) { self.value = value }
}
#endif
