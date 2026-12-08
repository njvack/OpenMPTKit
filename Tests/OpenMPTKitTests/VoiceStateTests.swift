import Foundation
import Clibopenmpt
import Testing
@testable import OpenMPTKit

private func renderSeconds(_ module: Module, _ seconds: Double) {
    let frames = 512
    var l = [Float](repeating: 0, count: frames)
    var r = l
    for _ in 0..<Int(seconds * 48_000) / frames {
        _ = l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                module.renderStereo(sampleRate: 48_000, frameCount: frames, left: lp.baseAddress!, right: rp.baseAddress!)
            }
        }
    }
}

@Test func voiceStatesCoverEveryPatternChannel() throws {
    let mod = try Module(data: Fixtures.modData)
    renderSeconds(mod, 0.05)
    let voices = mod.voices
    #expect(voices.count >= 4)
    #expect(voices.prefix(4).map(\.channel) == [0, 1, 2, 3])
    #expect(voices.prefix(4).map(\.slot) == [0, 1, 2, 3])
    #expect(mod.maxVoices >= 4)
}

@Test func modVoiceLooksLikeAmigaPlayback() throws {
    let mod = try Module(data: Fixtures.modData)
    #expect(mod.pitchMode == .amigaPeriods)
    renderSeconds(mod, 0.05)  // row 0: channel 0 plays C (period 428)
    let v = try #require(mod.voices.first)
    #expect(v.isActive)
    #expect(v.sample == 1)
    #expect(v.instrument == nil)
    #expect(v.period == 428 * 4)  // libopenmpt stores 4x Amiga periods
    #expect(v.flags.contains(.loop))
    #expect(!v.flags.contains(.background))
    #expect(v.sampleLength == 32)
    #expect(v.loopStart == 0 && v.loopEnd == 32)
    #expect(v.position >= 0 && v.position < 32)
    // PAL Paula clock / period ≈ 8287 Hz for C-2 at period 428.
    #expect(abs(v.frequency - 3_546_895.0 / 428.0) < 50)
    #expect(v.volume > 0)
}

@Test func inactiveChannelsAreReportedButNotActive() throws {
    let mod = try Module(data: Fixtures.modData)
    renderSeconds(mod, 0.05)  // only channel 0 has started at row 0
    let voices = mod.voices
    #expect(voices[0].isActive)
    #expect(!voices[3].isActive)
    #expect(voices[3].sample == nil)
}

@Test func voiceStatesRespectCapacity() throws {
    let mod = try Module(data: Fixtures.modData)
    renderSeconds(mod, 0.05)
    var buf = [openmpt_voice_state](repeating: .init(), count: 2)
    let n = buf.withUnsafeMutableBufferPointer { mod.voiceStates(into: $0) }
    #expect(n == 2)
}

@Test func snapshotsCarryVoices() throws {
    let renderer = Renderer(module: try Module(data: Fixtures.modData))
    let shared = PlayerShared(channels: 4, voicesPerSlot: 8, sampleRate: 48_000, sliceFrames: 256)
    let core = RealtimeCore(renderer: renderer, shared: shared, sliceFrames: 256)
    var l = [Float](repeating: 0, count: 1024)
    var r = l
    l.withUnsafeMutableBufferPointer { lp in
        r.withUnsafeMutableBufferPointer { rp in
            core.render(left: lp.baseAddress!, right: rp.baseAddress!, frames: 1024, hostTime: 1_000, ticksPerFrame: 1)
        }
    }
    let s = shared.state(atHostTime: 10_000)
    #expect(s.voices.count == 4)
    #expect(s.voices[0].isActive && s.voices[0].sample == 1)
}

@Test func voiceCaptureCanBeDisabled() throws {
    let renderer = Renderer(module: try Module(data: Fixtures.modData))
    let shared = PlayerShared(channels: 4, voicesPerSlot: 0, sampleRate: 48_000, sliceFrames: 256)
    let core = RealtimeCore(renderer: renderer, shared: shared, sliceFrames: 256)
    var l = [Float](repeating: 0, count: 512)
    var r = l
    l.withUnsafeMutableBufferPointer { lp in
        r.withUnsafeMutableBufferPointer { rp in
            core.render(left: lp.baseAddress!, right: rp.baseAddress!, frames: 512, hostTime: 1_000, ticksPerFrame: 1)
        }
    }
    #expect(shared.state(atHostTime: 10_000).voices.isEmpty)
}
