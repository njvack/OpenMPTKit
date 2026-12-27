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
    /// `nil` if the loop point isn't one of `rows` (e.g. an empty song).
    public let loopStartIndex: Int?
    /// Length of one pass through the song, in seconds. Infinite if the
    /// pattern data was too complex for libopenmpt to evaluate, in which
    /// case `rows` stops where evaluation gave up.
    public let durationSeconds: Double

    public init(rows: [Row], loopStartIndex: Int?, durationSeconds: Double) {
        self.rows = rows
        self.loopStartIndex = loopStartIndex
        self.durationSeconds = durationSeconds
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
