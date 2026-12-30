import Testing
@testable import OpenMPTKit

/// Append frames `range`, whose left samples are their own numbers and right
/// samples the negatives.
private func append(_ range: Range<Int>, to history: inout OutputHistory) {
    let left = range.map(Float.init)
    let right = left.map { -$0 }
    history.append(left: left, right: right, frames: range.count, at: Int64(range.lowerBound))
}

@Test func outputWindowStartsAtTheRequestedFrame() {
    var history = OutputHistory(capacity: 1000)
    append(100..<400, to: &history)
    append(400..<700, to: &history)

    let audio = history.audio(from: 350, frames: 100)
    #expect(audio.left == (350..<450).map(Float.init))
    #expect(audio.right == (350..<450).map { -Float($0) })
}

@Test func outputWindowIsSilentWhereNothingWasRendered() {
    var history = OutputHistory(capacity: 1000)
    #expect(history.audio(from: 47, frames: 3).left == [0, 0, 0])
    append(100..<200, to: &history)
    #expect(history.audio(from: 98, frames: 4).left == [0, 0, 100, 101])
    #expect(history.audio(from: 198, frames: 4).left == [198, 199, 0, 0])
    #expect(history.audio(from: 4996, frames: 4).left == [0, 0, 0, 0])
    #expect(history.audio(from: -4, frames: 4).left == [0, 0, 0, 0])
}

@Test func outputHistoryWrapsAround() {
    var history = OutputHistory(capacity: 100)
    for start in stride(from: 0, to: 700, by: 70) {
        append(start..<start + 70, to: &history)
    }
    #expect(history.count == 100)
    #expect(history.audio(from: 600, frames: 100).left == (600..<700).map(Float.init))
    // An append longer than the history keeps the end.
    append(700..<950, to: &history)
    #expect(history.audio(from: 850, frames: 100).left == (850..<950).map(Float.init))
}

@Test func outputFromBeforeAGapIsDropped() {
    var history = OutputHistory(capacity: 1000)
    append(0..<100, to: &history)
    append(150..<200, to: &history)
    #expect(history.audio(from: 99, frames: 52).left == [Float](repeating: 0, count: 51) + [150])
}

@Test func removedOutputCanBeReplaced() {
    var history = OutputHistory(capacity: 100)
    append(0..<150, to: &history)
    history.removeAll(from: 120)
    #expect(history.count == 70)
    #expect(history.audio(from: 118, frames: 4).left == [118, 119, 0, 0])
    history.append(left: [7, 8], right: [7, 8], frames: 2, at: 120)
    #expect(history.audio(from: 118, frames: 4).left == [118, 119, 7, 8])
}
