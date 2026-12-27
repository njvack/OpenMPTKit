/// Single-owner renderer for hosts that drive rendering themselves: offline
/// export, an AUv3 audio unit, tests.
///
/// `Renderer` takes ownership of a `Module` (`sending`), so the compiler
/// prevents any other code from touching that module afterwards. Like
/// `Module`, it is not `Sendable`: create it, then move it to the thread
/// that renders. For ordinary playback through `AVAudioEngine`, use
/// `Player`, which wraps a `Renderer` and handles cross-thread control.
public final class Renderer {
    public let sampleRate: Int
    /// Number of pattern channels (the length of `PlaybackState.channelVU`).
    public let numChannels: Int
    let module: Module

    public init(module: sending Module, sampleRate: Int = 48_000) {
        precondition(sampleRate > 0, "sampleRate must be positive")
        self.module = module
        self.sampleRate = sampleRate
        self.numChannels = module.numChannels
    }

    /// Render up to `frameCount` stereo float frames into the supplied
    /// buffers. Returns the number of frames rendered; fewer than
    /// requested (eventually 0) means the song ended. Unrendered frames are
    /// left untouched.
    public func render(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Int {
        module.renderStereo(sampleRate: Int32(sampleRate), frameCount: frameCount, left: left, right: right)
    }

    @discardableResult
    public func seek(toSeconds seconds: Double) -> Double { module.seek(toSeconds: seconds) }

    @discardableResult
    public func seek(order: Int, row: Int) -> Double { module.seek(order: order, row: row) }

    public func selectSubsong(_ subsong: Int) { module.selectSubsong(subsong) }

    /// `0` plays once, `-1` loops forever, `n` repeats n times.
    public func setRepeatCount(_ count: Int) { module.setRepeatCount(Int32(count)) }

    public func setRenderParameter(_ parameter: Module.RenderParameter) { module.setRenderParameter(parameter) }

    public func setControl(_ control: Module.Control) { module.setControl(control) }

    /// Silence a pattern channel or let it sound again. See
    /// ``Module/setMuted(_:channel:)``.
    public func setMuted(_ isMuted: Bool, channel: Int) { module.setMuted(isMuted, channel: channel) }

    /// Current state, read directly from the module (not extrapolated).
    public var state: PlaybackState {
        let tick = module.tickState
        return PlaybackState(
            positionSeconds: module.positionSeconds,
            order: module.currentOrder,
            pattern: module.currentPattern,
            row: module.currentRow,
            tick: tick.tick,
            ticksPerRow: tick.ticksPerRow,
            tickProgress: tick.framesPerTick > 0
                ? Double(tick.framesPerTick - tick.framesUntilTickEnd) / Double(tick.framesPerTick) : 0,
            speed: module.currentSpeed,
            tempo: module.currentTempo,
            playingChannels: module.currentPlayingChannels,
            subsong: module.selectedSubsong,
            channelVU: (0..<numChannels).map {
                ChannelVU(left: module.channelVULeft($0), right: module.channelVURight($0))
            },
            voices: module.voices,
            isPaused: false,
            hasEnded: false
        )
    }
}
