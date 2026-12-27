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

/// The last stretch of rendered audio, and when it reaches the output, so a
/// scope can show what is audible now.
///
/// Fixed capacity, oldest frames overwritten first. Uniquely owned
/// (~Copyable) storage: safe to move between threads.
struct OutputHistory: ~Copyable, @unchecked Sendable {
    /// A jump in host time this big between appends means the output stopped
    /// in between, so what came before is no longer "just now".
    static let gapSeconds = 0.1

    let capacity: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let hostTicksPerFrame: Double
    /// Number of valid frames (≤ capacity).
    private(set) var count = 0
    /// Index the next append writes to.
    private var next = 0
    /// Host time just after the newest frame (before latency).
    private var endStamp: UInt64 = 0

    init(capacity: Int, sampleRate: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        hostTicksPerFrame = HostClock.ticksPerSecond / Double(sampleRate)
        left = .allocate(capacity: capacity)
        left.initialize(repeating: 0, count: capacity)
        right = .allocate(capacity: capacity)
        right.initialize(repeating: 0, count: capacity)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    /// Add `frames` frames, the first of which reaches the output at host
    /// time `stamp`. Doesn't allocate.
    mutating func append(
        left newLeft: UnsafePointer<Float>,
        right newRight: UnsafePointer<Float>,
        frames: Int,
        stamp: UInt64
    ) {
        guard frames > 0 else {
            return
        }
        let gap = abs(Double(stamp) - Double(endStamp))
        if gap > Self.gapSeconds * HostClock.ticksPerSecond {
            count = 0
        }
        var done = max(0, frames - capacity)
        while done < frames {
            let n = min(frames - done, capacity - next)
            (left + next).update(from: newLeft + done, count: n)
            (right + next).update(from: newRight + done, count: n)
            next = (next + n) % capacity
            done += n
        }
        count = min(count + frames, capacity)
        endStamp = stamp &+ UInt64(Double(frames) * hostTicksPerFrame)
    }

    /// Copy everything into `other`, oldest first. Doesn't allocate.
    func copyAll(into other: inout OutputHistory) {
        var remaining = count
        while remaining > 0 {
            let start = (next - remaining + capacity) % capacity
            let n = min(remaining, capacity - start)
            let age = UInt64(Double(remaining) * hostTicksPerFrame)
            other.append(left: left + start, right: right + start, frames: n, stamp: endStamp > age ? endStamp - age : 0)
            remaining -= n
        }
    }

    /// Move everything into `other`, leaving this history empty.
    mutating func drain(into other: inout OutputHistory) {
        copyAll(into: &other)
        count = 0
    }

    /// The `frames` frames that reached the output just before host time
    /// `stamp`. Silent where nothing was rendered or it is no longer kept.
    /// Allocates (reader side only).
    func audio(endingAt stamp: UInt64, frames: Int) -> StereoAudio {
        // How far the newest frame is ahead of `stamp`; negative if the
        // output has stopped.
        let ahead = Int(((Double(endStamp) - Double(stamp)) / hostTicksPerFrame).rounded())
        // Positions counted from the oldest frame kept.
        let end = count - ahead
        let start = end - frames
        let kept = max(start, 0)..<max(max(start, 0), min(end, count))

        func window(_ samples: UnsafeMutablePointer<Float>) -> [Float] {
            var window = [Float](repeating: 0, count: frames)
            for position in kept {
                window[position - start] = samples[(next - count + position + capacity) % capacity]
            }
            return window
        }
        return StereoAudio(left: window(left), right: window(right))
    }
}
