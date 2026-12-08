/// Per-channel VU level, 0...1 (can exceed 1 when clipping).
public struct ChannelVU: Sendable, Hashable {
    public var left: Float
    public var right: Float

    public init(left: Float, right: Float) {
        self.left = left
        self.right = right
    }

    public static let zero = ChannelVU(left: 0, right: 0)
}

/// A snapshot of playback state, taken on the render thread at the end of a
/// render slice.
public struct PlaybackState: Sendable, Hashable {
    /// Host time (mach ticks on Apple platforms) at which this state is
    /// audible, including the output's presentation latency. Zero for
    /// states that were never rendered.
    public var hostTime: UInt64
    public var positionSeconds: Double
    public var order: Int
    /// Pattern playing at `order`; may be negative for separator orders.
    public var pattern: Int
    public var row: Int
    public var speed: Int
    public var tempo: Double
    public var playingChannels: Int
    public var subsong: Int
    /// One entry per pattern channel.
    public var channelVU: [ChannelVU]
    /// Mixer voices: one per pattern channel, then active background
    /// voices. Empty if voice capture is disabled.
    public var voices: [VoiceState]
    public var isPaused: Bool
    /// The song reached its end (after any requested repeats).
    public var hasEnded: Bool
}

/// Low-rate song events, derived from `PlaybackState`.
public enum PlaybackEvent: Sendable, Hashable {
    /// A new row became audible.
    case row(order: Int, pattern: Int, row: Int)
    /// The song finished playing.
    case ended
}
