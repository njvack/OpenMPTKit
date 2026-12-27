import Testing
@testable import OpenMPTKit

private let sampleRate = 48_000
private let ticksPerFrame = HostClock.ticksPerSecond / Double(sampleRate)
private func stamp(frame: Int) -> UInt64 { UInt64(Double(frame) * ticksPerFrame) }

/// Append frames `range`, whose left samples are their own numbers and right
/// samples the negatives, stamped as if frame 0 were at host time 0.
private func append(_ range: Range<Int>, to history: inout OutputHistory, shiftedBy shift: Int = 0) {
    let left = range.map(Float.init)
    let right = left.map { -$0 }
    history.append(left: left, right: right, frames: range.count, stamp: stamp(frame: range.lowerBound + shift))
}

@Test func outputWindowEndsAtTheRequestedTime() {
    var history = OutputHistory(capacity: 1000, sampleRate: sampleRate)
    append(100..<400, to: &history)
    append(400..<700, to: &history)

    let audio = history.audio(endingAt: stamp(frame: 450), frames: 100)
    #expect(audio.left == (350..<450).map(Float.init))
    #expect(audio.right == (350..<450).map { -Float($0) })
}

@Test func outputWindowIsSilentWhereNothingWasRendered() {
    var history = OutputHistory(capacity: 1000, sampleRate: sampleRate)
    #expect(history.audio(endingAt: stamp(frame: 50), frames: 3).left == [0, 0, 0])
    append(100..<200, to: &history)
    #expect(history.audio(endingAt: stamp(frame: 102), frames: 4).left == [0, 0, 100, 101])
    #expect(history.audio(endingAt: stamp(frame: 202), frames: 4).left == [198, 199, 0, 0])
    #expect(history.audio(endingAt: stamp(frame: 5000), frames: 4).left == [0, 0, 0, 0])
    #expect(history.audio(endingAt: stamp(frame: 10), frames: 4).left == [0, 0, 0, 0])
}

@Test func outputHistoryWrapsAround() {
    var history = OutputHistory(capacity: 100, sampleRate: sampleRate)
    for start in stride(from: 0, to: 700, by: 70) {
        append(start..<start + 70, to: &history)
    }
    #expect(history.count == 100)
    #expect(history.audio(endingAt: stamp(frame: 700), frames: 100).left == (600..<700).map(Float.init))
    // An append longer than the history keeps the end.
    append(700..<950, to: &history)
    #expect(history.audio(endingAt: stamp(frame: 950), frames: 100).left == (850..<950).map(Float.init))
}

@Test func drainingOutputKeepsOrderAndTime() {
    var staging = OutputHistory(capacity: 100, sampleRate: sampleRate)
    var shared = OutputHistory(capacity: 300, sampleRate: sampleRate)
    append(0..<80, to: &staging)
    staging.drain(into: &shared)
    append(80..<140, to: &staging)  // wraps inside staging
    append(140..<170, to: &staging)
    staging.drain(into: &shared)
    #expect(staging.count == 0)
    #expect(shared.audio(endingAt: stamp(frame: 170), frames: 170).left == (0..<170).map(Float.init))
}

@Test func outputFromBeforeAGapIsDropped() {
    var history = OutputHistory(capacity: 1000, sampleRate: sampleRate)
    append(0..<100, to: &history)
    append(100..<200, to: &history, shiftedBy: sampleRate)  // the engine stopped for a second
    let end = stamp(frame: 200 + sampleRate)
    #expect(history.audio(endingAt: end, frames: 101).left == [0] + (100..<200).map(Float.init))
}
