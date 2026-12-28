/// Every row of a subsong in the order it plays, with start times.
///
/// Built in one pass of libopenmpt's sequencer without rendering audio
/// (`patches/03-song-timeline.patch`), so pattern breaks, position jumps,
/// pattern loops and tempo changes are already applied: a row inside a
/// pattern loop appears once per pass, and rows that never play are absent.
///
/// The song ends where playback would reach a row it has already played.
/// That row is the loop point: `rows[loopStartIndex...]` is the section
/// that repeats when the song loops, and `rows[..<loopStartIndex]` is the
/// intro. Most songs that simply end restart from the top, so
/// `loopStartIndex` is often 0.
///
/// A further subsong also ends where it would run into a row of an earlier
/// one, which is how a jingle at the end of the order list stops. It has no
/// loop point then, and plays once however ``Looping`` is set.
public struct SongTimeline: Sendable, Hashable {
    /// One played row.
    public struct Row: Sendable, Hashable {
        public let order: Int
        public let pattern: Int
        public let row: Int
        /// When the row starts, in seconds from the start of the subsong.
        /// Comes from the same calculation as `durationSeconds`, which
        /// libopenmpt calls approximate: it matches rendering to the frame
        /// on the MOD, S3M and XM test files libopenmpt ships, but drifts
        /// on its MPTM test file.
        public let startSeconds: Double

        public init(order: Int, pattern: Int, row: Int, startSeconds: Double) {
            self.order = order
            self.pattern = pattern
            self.row = row
            self.startSeconds = startSeconds
        }
    }

    public let rows: [Row]
    /// Index into `rows` where playback continues when the song loops, or
    /// `nil` if the song has no loop point of its own (e.g. a subsong that
    /// ends by running into another).
    public let loopStartIndex: Int?
    /// Length of one pass through the song, in seconds. Infinite if the
    /// pattern data was too complex for libopenmpt to evaluate, in which
    /// case `rows` stops where evaluation gave up.
    public let durationSeconds: Double

    /// Whether the song was written to loop: it jumps back with a position
    /// jump, or restarts somewhere after its beginning. `false` for a song
    /// that runs off the end of its order list, which only starts over
    /// because trackers go around.
    public let isWrittenToLoop: Bool

    public init(rows: [Row], loopStartIndex: Int?, durationSeconds: Double, isWrittenToLoop: Bool = false) {
        self.rows = rows
        self.loopStartIndex = loopStartIndex
        self.durationSeconds = durationSeconds
        self.isWrittenToLoop = isWrittenToLoop
    }

    // MARK: - Looping

    /// Length of the song played with `looping`, including the repeats and
    /// the fade. `nil` if it never ends or its length can't be worked out. A
    /// song with no loop point plays once whatever `looping` says.
    ///
    /// Assumes every time around the loop takes as long as the first, which
    /// is off for songs whose tempo at the end differs from the tempo they
    /// first reached the loop point with.
    public func durationSeconds(looping: Looping) -> Double? {
        if let onlyEnd {
            return onlyEnd
        }
        guard case .repeats(let count, let fadeOut) = looping, durationSeconds.isFinite else {
            return nil
        }
        guard let loop = loopSection else {
            return durationSeconds
        }
        return durationSeconds + Double(max(0, count)) * loop.length + max(0, fadeOut)
    }

    /// Where in the first time through the song `seconds` of playing is,
    /// for showing a position in a song that loops forever.
    public func secondsInFirstPass(at seconds: Double) -> Double {
        guard let loop = loopSection else {
            return seconds
        }
        return seconds - Double(loop.loops(atSeconds: seconds)) * loop.length
    }

    /// When the song ends, if it can only play once because it runs into
    /// another subsong. `nil` if it can loop, or if that isn't known.
    var onlyEnd: Double? {
        !rows.isEmpty && loopStartIndex == nil && durationSeconds.isFinite ? durationSeconds : nil
    }

    var loopSection: LoopSection? {
        loopStartIndex.flatMap { LoopSection(start: rows[$0].startSeconds, end: durationSeconds) }
    }

    // MARK: - Lookup

    /// Index of the row playing at `seconds`, clamped to the timeline.
    /// `nil` only if the timeline is empty. O(log n).
    public func index(atSeconds seconds: Double) -> Int? {
        guard !rows.isEmpty else {
            return nil
        }
        // Last row whose start is <= seconds.
        var low = 0
        var high = rows.count
        while low < high {
            let mid = (low + high) / 2
            if rows[mid].startSeconds <= seconds {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return max(low - 1, 0)
    }
}
