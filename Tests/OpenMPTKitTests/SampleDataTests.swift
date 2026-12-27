import Foundation
import Testing
@testable import OpenMPTKit

@Test func sampleDataHasWaveformAndLoop() throws {
    let info = try ModuleInfo(data: Fixtures.modData)
    let sample = try #require(info.sampleData(1))
    #expect(sample.length == 32)
    #expect(sample.channels.count == 1)
    #expect(sample.bitDepth == 8)
    #expect(sample.channels[0] == (0..<32).map { $0 < 16 ? 0.5 : -0.5 })
    #expect(sample.loop == SampleData.Loop(frames: 0..<32, isPingPong: false))
    #expect(sample.sustainLoop == nil)
    // PAL middle C at finetune 0.
    #expect(sample.middleCRate == 8287)
}

@Test func missingAndEmptySamplesHaveNoData() throws {
    let info = try ModuleInfo(data: Fixtures.modData)
    #expect(info.sampleData(0) == nil)
    #expect(info.sampleData(2) == nil)   // an empty slot
    #expect(info.sampleData(32) == nil)
    #expect(info.sampleData(-1) == nil)
    #expect(info.sampleData(.max) == nil)
}

/// The voice state and the sample data come from different patches; a
/// playhead needs them to agree.
@Test(arguments: ["test.mod", "test.s3m"])
func sampleDataMatchesVoices(name: String) throws {
    let module = try Module(url: Fixtures.vendoredModule(name))
    var left = [Float](repeating: 0, count: 512)
    var right = left
    var compared = 0
    for _ in 0..<200 {
        guard module.renderStereo(sampleRate: 48_000, frameCount: 512, left: &left, right: &right) > 0 else {
            break
        }
        for voice in module.voices where voice.isActive && !voice.flags.contains(.opl) {
            guard let number = voice.sample else {
                continue
            }
            let sample = try #require(module.sampleData(number))
            #expect(sample.length == voice.sampleLength)
            #expect(sample.channels.count == (voice.flags.contains(.stereo) ? 2 : 1))
            #expect(sample.bitDepth == (voice.flags.contains(.sixteenBit) ? 16 : 8))
            #expect(sample.channels.allSatisfy { $0.count == sample.length && $0.allSatisfy { abs($0) <= 1 } })
            compared += 1
        }
    }
    #expect(compared > 0)
}

/// Expected values are the ones libopenmpt's own test suite checks.
@Test func sampleDataHasPingPongAndSustainLoops() throws {
    let xm = try ModuleInfo(url: Fixtures.vendoredModule("test.xm"))
    #expect(xm.sampleData(1)?.length == 16)
    #expect(xm.sampleData(1)?.loop == SampleData.Loop(frames: 1..<8, isPingPong: true))

    let mptm = try #require(try ModuleInfo(url: Fixtures.vendoredModule("test.mptm")).sampleData(1))
    #expect(mptm.middleCRate == 9001)
    #expect(mptm.loop == SampleData.Loop(frames: 1..<8, isPingPong: false))
    #expect(mptm.sustainLoop == SampleData.Loop(frames: 1..<7, isPingPong: true))
}

@Test func stereoSixteenBitSampleIsSplitIntoChannels() throws {
    let sample = try #require(try ModuleInfo(url: Fixtures.vendoredModule("test.mptm")).sampleData(2))
    #expect(sample.bitDepth == 16)
    #expect(sample.channels.map(\.count) == [16, 16])
    #expect(sample.channels[0] != sample.channels[1])
    #expect(sample.middleCRate == 16000)
}
