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

/// What is audible at a moment in time.
///
/// libopenmpt advances a song one *tick* at a time; everything here except
/// the extrapolated fields is fixed for the whole tick. `positionSeconds`,
/// `tickProgress` and each voice's `position` are extrapolated to the moment
/// you asked, so a playhead moves smoothly between ticks.
public struct PlaybackState: Sendable, Hashable {
    /// Song position in seconds, extrapolated within the tick.
    public var positionSeconds: Double
    public var order: Int
    /// Pattern playing at `order`; may be negative for separator orders.
    public var pattern: Int
    public var row: Int
    /// Tick within the row, 0-based.
    public var tick: Int
    /// Ticks on this row (speed, plus any pattern delays).
    public var ticksPerRow: Int
    /// How far through the current tick, 0..<1.
    public var tickProgress: Double
    public var speed: Int
    public var tempo: Double
    public var playingChannels: Int
    public var subsong: Int
    /// One entry per pattern channel, for the tick.
    public var channelVU: [ChannelVU]
    /// Mixer voices: one per pattern channel, then active background
    /// voices. Positions are extrapolated within the tick. Empty if voice
    /// capture is disabled.
    public var voices: [VoiceState]
    public var isPaused: Bool
    /// The song reached its end (after any requested repeats).
    public var hasEnded: Bool
}

/// Things app logic reacts to, delivered in order when they become
/// audible. None are dropped.
public enum PlaybackEvent: Sendable, Hashable {
    /// Audio started: the first tick after the player was created or
    /// after `stop()`.
    case started
    case paused
    case resumed
    /// `stop()` took effect (playback paused and rewound to the start).
    case stopped
    /// A seek took effect; carries where playback landed.
    case seeked(order: Int, row: Int, seconds: Double)
    /// A new row started (including a row repeated by a pattern loop).
    case row(order: Int, pattern: Int, row: Int)
    /// `selectSubsong(_:)` took effect; playback is at the subsong's start.
    case subsongChanged(Int)
    /// The song finished playing.
    case ended
}
