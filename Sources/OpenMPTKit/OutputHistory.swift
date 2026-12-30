/// A stretch of stereo audio, as float samples in -1...1. Loud songs can go
/// beyond that range.
public struct StereoAudio: Sendable, Hashable {
    public let left: [Float]
    public let right: [Float]

    public init(left: [Float], right: [Float]) {
        self.left = left
        self.right = right
    }
}

/// The last stretch of rendered audio, and when it is heard. A scope shows the
/// part that is audible now, and the part that isn't heard yet can be queued
/// again if the output loses it.
///
/// Fixed capacity, oldest frames overwritten first. Uniquely owned
/// (~Copyable) storage: safe to move between threads.
struct OutputHistory: ~Copyable, @unchecked Sendable {
    let capacity: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    /// Number of valid frames (≤ capacity).
    private(set) var count = 0
    /// The frame after the newest one. Frame `f` is stored at `f % capacity`.
    private(set) var end: Int64 = 0

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        left = .allocate(capacity: capacity)
        left.initialize(repeating: 0, count: capacity)
        right = .allocate(capacity: capacity)
        right.initialize(repeating: 0, count: capacity)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    /// Add `frames` frames, the first of which is heard at `frame`. If that
    /// isn't where the last ones ended, those are forgotten.
    mutating func append(
        left newLeft: UnsafePointer<Float>,
        right newRight: UnsafePointer<Float>,
        frames: Int,
        at frame: Int64
    ) {
        if frame != end {
            count = 0
        }
        end = frame + Int64(frames)
        var done = max(0, frames - capacity)
        while done < frames {
            let index = Int((frame + Int64(done)) % Int64(capacity))
            let n = min(frames - done, capacity - index)
            (left + index).update(from: newLeft + done, count: n)
            (right + index).update(from: newRight + done, count: n)
            done += n
        }
        count = min(count + frames, capacity)
    }

    /// The same audio, with room for twice as much.
    func enlarged() -> OutputHistory {
        var larger = OutputHistory(capacity: 2 * capacity)
        let audio = audio(from: end - Int64(count), frames: count)
        larger.append(left: audio.left, right: audio.right, frames: count, at: end - Int64(count))
        return larger
    }

    /// Forget `frame` and everything after it.
    mutating func removeAll(from frame: Int64) {
        guard frame < end else {
            return
        }
        count = max(0, count - Int(end - frame))
        end = frame
    }

    /// `frames` frames starting at `frame`. Silent where nothing was rendered
    /// or it is no longer kept.
    func audio(from frame: Int64, frames: Int) -> StereoAudio {
        let first = max(frame, end - Int64(count))
        let last = min(frame + Int64(frames), end)

        func window(_ samples: UnsafeMutablePointer<Float>) -> [Float] {
            var window = [Float](repeating: 0, count: frames)
            for position in first..<max(first, last) {
                window[Int(position - frame)] = samples[Int(position % Int64(capacity))]
            }
            return window
        }
        return StereoAudio(left: window(left), right: window(right))
    }
}
