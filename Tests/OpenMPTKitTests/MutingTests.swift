import Foundation
import Testing
@testable import OpenMPTKit

private let sampleRate: Int32 = 48_000

/// Render `seconds` of `module` and return the left channel.
private func render(_ module: Module, seconds: Double) -> [Float] {
    let count = Int(seconds * Double(sampleRate))
    var left = [Float](repeating: 0, count: count)
    var right = left
    let rendered = module.renderStereo(sampleRate: sampleRate, frameCount: count, left: &left, right: &right)
    return Array(left.prefix(rendered))
}

private func isSilent(_ audio: [Float]) -> Bool {
    audio.allSatisfy { abs($0) < 1e-4 }
}

/// `Fixtures.mod` has its only notes on channel 2 (index 1).
@Test func mutingSilencesOneChannel() throws {
    let module = try Module(data: Fixtures.mod(orders: [0], patternCount: 1))
    #expect(!isSilent(render(module, seconds: 0.5)))

    module.setMuted(true, channel: 0)
    #expect(!isSilent(render(module, seconds: 0.5)))

    module.setMuted(true, channel: 1)
    _ = render(module, seconds: 0.1)  // the volume ramps down
    #expect(isSilent(render(module, seconds: 0.5)))
    #expect(module.voices[1].flags.contains(.muted))
    #expect(module.voices[1].isActive)

    module.setMuted(false, channel: 1)
    #expect(!isSilent(render(module, seconds: 0.5)))
    #expect(!module.voices[1].flags.contains(.muted))
}

@Test func mutingSurvivesSeekingAndSubsongSelection() throws {
    let module = try Module(data: Fixtures.mod(orders: [0, 0], patternCount: 1))
    module.setMuted(true, channel: 1)
    module.seek(toSeconds: 1)
    #expect(isSilent(render(module, seconds: 1)))
    module.seek(order: 1, row: 0)
    #expect(isSilent(render(module, seconds: 1)))
    module.selectSubsong(0)
    #expect(isSilent(render(module, seconds: 1)))
}

/// Scream Tracker 3 ignores the effects on channels muted in the file. A
/// listener's mute must not do that, or the song plays differently.
@Test(arguments: ["test.mod", "test.s3m", "test.xm", "test.mptm"])
func mutingEverythingPlaysTheSameRows(name: String) throws {
    func rows(muted: Bool) throws -> [[Int]] {
        let module = try Module(url: Fixtures.vendoredModule(name))
        if muted {
            for channel in 0..<module.numChannels {
                module.setMuted(true, channel: channel)
            }
        }
        var rows: [[Int]] = []
        for _ in 0..<2000 {
            guard !render(module, seconds: 0.01).isEmpty else {
                break
            }
            rows.append([module.currentOrder, module.currentRow, module.currentSpeed, Int(module.currentTempo)])
        }
        return rows
    }
    #expect(try rows(muted: true) == rows(muted: false))
}

@Test func s3mEffectsStillRunOnMutedChannels() throws {
    // Channel 1 loops rows 0–1 once and then jumps to order 1.
    let data = Fixtures.s3m(effects: [
        .init(row: 0, command: "S", parameter: 0xB0),
        .init(row: 1, command: "S", parameter: 0xB1),
        .init(row: 2, command: "C", parameter: 0),
    ])
    func rows(muted: Bool) throws -> [Int] {
        let module = try Module(data: data)
        module.setMuted(muted, channel: 0)
        var rows: [Int] = []
        for _ in 0..<60 {
            _ = render(module, seconds: 0.01)
            if rows.last != module.currentRow {
                rows.append(module.currentRow)
            }
        }
        return rows
    }
    #expect(try rows(muted: false).prefix(5) == [0, 1, 0, 1, 2])
    #expect(try rows(muted: true) == rows(muted: false))
}

@Test func channelMaskHoldsEveryChannel() {
    let mask = ChannelMask([0, 63, 64, 255])
    #expect((0..<ChannelMask.capacity).filter(mask.contains) == [0, 63, 64, 255])
}
