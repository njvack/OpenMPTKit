/// What to do when a song reaches its loop point (see ``SongTimeline``).
public enum Looping: Sendable, Hashable {
    /// Go around until stopped.
    case forever
    /// Play the looping section `count` more times. Then, if `fadeOut` is
    /// more than zero, go around again while fading to silence over that
    /// many seconds; otherwise stop at the loop point.
    case repeats(Int, fadeOut: Double)

    /// Play the song once and stop at the loop point.
    public static let once = Looping.repeats(0, fadeOut: 0)
}

/// The part of a song that repeats, in seconds from its start.
struct LoopSection: Sendable, Hashable {
    let start: Double
    let end: Double

    /// `nil` unless the section has a finite, positive length.
    init?(start: Double, end: Double) {
        guard start.isFinite, end.isFinite, end > start else {
            return nil
        }
        self.start = start
        self.end = end
    }

    var length: Double { end - start }

    /// How many times playback has gone back to the loop point after
    /// `seconds` of playing.
    func loops(atSeconds seconds: Double) -> Int {
        guard seconds >= end else {
            return 0
        }
        return Int(clamping: Int64(min((seconds - start) / length, 1e9)))
    }
}
