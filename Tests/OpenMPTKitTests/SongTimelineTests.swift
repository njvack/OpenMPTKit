import Foundation
import Testing
@testable import OpenMPTKit

private let rowSeconds = 0.12  // speed 6, tempo 125

private func vendoredModule(_ name: String) -> URL {
    URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/Clibopenmpt/test/\(name)")
}

private func positions(_ timeline: SongTimeline) -> [[Int]] {
    timeline.rows.map { [$0.order, $0.row] }
}

// MARK: - Sequencing

@Test func straightSongPlaysEveryRowInOrder() throws {
    let mod = try Module(data: Fixtures.mod(orders: [0, 1], patternCount: 2))
    let timeline = try #require(mod.timeline())

    #expect(timeline.rows.count == 128)
    #expect(positions(timeline) == (0..<2).flatMap { o in (0..<64).map { [o, $0] } })
    #expect(timeline.rows.map(\.pattern) == Array(repeating: 0, count: 64) + Array(repeating: 1, count: 64))
    #expect(timeline.loopStartIndex == 0)
    #expect(abs(timeline.durationSeconds - mod.durationSeconds) < 1e-9)
}

@Test func startTimesFollowSpeedAndTempo() throws {
    let mod = try Module(data: Fixtures.mod(orders: [0], patternCount: 1))
    let timeline = try #require(mod.timeline())

    for (i, row) in timeline.rows.enumerated() {
        #expect(abs(row.startSeconds - Double(i) * rowSeconds) < 1e-6)
    }
    #expect(abs(timeline.durationSeconds - 64 * rowSeconds) < 1e-6)
}

@Test func patternBreakEndsThePatternEarly() throws {
    // D00 on row 3: break to the start of the next order. (A nonzero target
    // row isn't tested here: libopenmpt treats this generated MOD as an old
    // tracker that ignores Dxx's parameter, which is its call to make.)
    let mod = try Module(data: Fixtures.mod(
        orders: [0, 1], patternCount: 2,
        effects: [.init(pattern: 0, row: 3, command: 0xD, parameter: 0x00)]
    ))
    let timeline = try #require(mod.timeline())

    let expected = (0...3).map { [0, $0] } + (0..<64).map { [1, $0] }
    #expect(positions(timeline) == expected)
}

@Test func positionJumpBackwardsMarksTheLoopPoint() throws {
    // Order 1 jumps forward to order 2 at row 7; order 2 ends by jumping
    // back to order 1, so order 0 is an intro and orders 1–2 loop.
    let mod = try Module(data: Fixtures.mod(
        orders: [0, 1, 2], patternCount: 3,
        effects: [
            .init(pattern: 1, row: 7, command: 0xB, parameter: 2),
            .init(pattern: 2, row: 63, command: 0xB, parameter: 1),
        ]
    ))
    let timeline = try #require(mod.timeline())

    let expected = (0..<64).map { [0, $0] } + (0...7).map { [1, $0] } + (0..<64).map { [2, $0] }
    #expect(positions(timeline) == expected)
    #expect(timeline.loopStartIndex == 64)
    #expect(timeline.rows[64].order == 1 && timeline.rows[64].row == 0)
}

@Test func patternLoopRepeatsRowsOncePerPass() throws {
    // E60 sets the loop start at row 0; E62 on row 3 plays rows 0–3 two more times.
    let mod = try Module(data: Fixtures.mod(
        orders: [0], patternCount: 1,
        effects: [
            .init(pattern: 0, row: 0, command: 0xE, parameter: 0x60),
            .init(pattern: 0, row: 3, command: 0xE, parameter: 0x62),
        ]
    ))
    let timeline = try #require(mod.timeline())

    let loop = (0...3).map { [0, $0] }
    let expected = loop + loop + loop + (4..<64).map { [0, $0] }
    #expect(positions(timeline) == expected)
    #expect(abs(timeline.durationSeconds - 72 * rowSeconds) < 1e-6)
}

@Test func timelineDoesNotMovePlayback() throws {
    let mod = try Module(data: Fixtures.mod(orders: [0, 1], patternCount: 2))
    mod.seek(order: 1, row: 10)
    let before = mod.positionSeconds
    _ = mod.timeline()
    #expect(mod.positionSeconds == before)
}

@Test func moduleInfoTimelineMatchesModule() throws {
    let data = Fixtures.mod(orders: [0, 1], patternCount: 2)
    let info = try ModuleInfo(data: data)
    let mod = try Module(data: data)
    #expect(info.timeline() == mod.timeline())
}

@Test(arguments: ["test.mod", "test.s3m", "test.xm", "test.mptm"])
func vendoredModulesHaveOrderedTimelines(name: String) throws {
    let mod = try Module(url: vendoredModule(name))
    let timeline = try #require(mod.timeline())

    #expect(!timeline.rows.isEmpty)
    #expect(zip(timeline.rows, timeline.rows.dropFirst()).allSatisfy { $0.startSeconds <= $1.startSeconds })
    if timeline.durationSeconds.isFinite, let last = timeline.rows.last {
        #expect(last.startSeconds < timeline.durationSeconds)
    }
}

/// The rows a real render plays, with start times: render tick by tick and
/// note each tick 0. This is the reference the timeline must match.
private func renderedRows(_ mod: Module, limit: Int) -> [(order: Int, row: Int, seconds: Double)] {
    let sampleRate: Int32 = 8000
    var left = [Float](repeating: 0, count: 8192)
    var right = [Float](repeating: 0, count: 8192)
    var played: [(order: Int, row: Int, seconds: Double)] = []
    var frames = 0
    func render(_ count: Int) -> Int {
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                mod.renderStereo(sampleRate: sampleRate, frameCount: min(count, l.count), left: l.baseAddress!, right: r.baseAddress!)
            }
        }
    }
    while played.count < limit {
        // Render one frame to start the next tick, then read where it is.
        guard render(1) == 1 else { break }
        let tick = mod.tickState
        if tick.isFading { break }
        if tick.tick == 0 {
            played.append((mod.currentOrder, mod.currentRow, Double(frames) / Double(sampleRate)))
        }
        frames += 1
        var remaining = tick.framesUntilTickEnd
        while remaining > 0 {
            let n = render(remaining)
            guard n > 0 else { break }
            frames += n
            remaining -= n
        }
    }
    return played
}

@Test(arguments: ["test.mod", "test.s3m", "test.xm", "test.mptm"])
func timelineMatchesWhatRenderingPlays(name: String) throws {
    let timeline = try #require(try Module(url: vendoredModule(name)).timeline())
    let limit = min(timeline.rows.count, 300)
    let played = renderedRows(try Module(url: vendoredModule(name)), limit: limit)

    #expect(played.count == limit)
    for (expected, actual) in zip(timeline.rows, played) {
        #expect(expected.order == actual.order && expected.row == actual.row)
        // Within one frame at 8 kHz. libopenmpt's length calculation is only
        // approximate for some MPTM features; its test.mptm drifts ~11%.
        guard name != "test.mptm" else { continue }
        #expect(abs(expected.startSeconds - actual.seconds) < 1.0 / 8000 + 1e-9)
    }
}

// MARK: - Lookup

@Test func indexAtSecondsFindsThePlayingRow() {
    let rows = (0..<4).map { SongTimeline.Row(order: 0, pattern: 0, row: $0, startSeconds: Double($0)) }
    let timeline = SongTimeline(rows: rows, loopStartIndex: 0, durationSeconds: 4)

    #expect(timeline.index(atSeconds: -1) == 0)
    #expect(timeline.index(atSeconds: 0) == 0)
    #expect(timeline.index(atSeconds: 1.5) == 1)
    #expect(timeline.index(atSeconds: 2) == 2)
    #expect(timeline.index(atSeconds: 99) == 3)
    #expect(SongTimeline(rows: [], loopStartIndex: nil, durationSeconds: 0).index(atSeconds: 1) == nil)
}
