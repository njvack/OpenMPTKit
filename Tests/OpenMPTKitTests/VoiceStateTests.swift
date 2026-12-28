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
    let shared = PlayerShared(channels: 4, voicesPerSlot: 8, sampleRate: 48_000)
    let core = RealtimeCore(renderer: renderer, shared: shared)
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
    let shared = PlayerShared(channels: 4, voicesPerSlot: 0, sampleRate: 48_000)
    let core = RealtimeCore(renderer: renderer, shared: shared)
    var l = [Float](repeating: 0, count: 512)
    var r = l
    l.withUnsafeMutableBufferPointer { lp in
        r.withUnsafeMutableBufferPointer { rp in
            core.render(left: lp.baseAddress!, right: rp.baseAddress!, frames: 512, hostTime: 1_000, ticksPerFrame: 1)
        }
    }
    #expect(shared.state(atHostTime: 10_000).voices.isEmpty)
}

@Test func loopedVoiceExtrapolationWraps() throws {
    var raw = openmpt_voice_state()
    raw.flags = OPENMPT_VOICE_ACTIVE | OPENMPT_VOICE_LOOP
    raw.position = 30
    raw.increment = 0.5
    raw.loop_start = 0
    raw.loop_end = 32
    raw.length = 32
    let v = VoiceState(raw).advanced(byFrames: 10)  // +5 → 35 → wraps to 3
    #expect(abs(v.position - 3) < 1e-9)

    raw.flags |= OPENMPT_VOICE_PINGPONG_LOOP
    let p = VoiceState(raw).advanced(byFrames: 10)  // 30 + 5 → bounces off 32 → 29, backwards
    #expect(abs(p.position - 29) < 1e-9)
    #expect(p.flags.contains(.backwards))

    raw.flags = OPENMPT_VOICE_ACTIVE  // one-shot: clamps at the end
    let o = VoiceState(raw).advanced(byFrames: 10)
    #expect(o.position == 32)
}

@Test func adlibVoicesHaveTheChipsRegisters() throws {
    let module = try Module(data: Fixtures.adlibS3MData)
    renderSeconds(module, 0.05)
    let voice = try #require(module.voices.first)
    #expect(voice.flags.contains(.opl))
    let opl = try #require(voice.opl)
    let patch = Fixtures.adlibPatch
    #expect(opl.voice == 0)
    #expect([opl.modulator.characteristics, opl.carrier.characteristics] == [patch[0], patch[1]])
    #expect(opl.modulator.level == patch[2])
    #expect([opl.modulator.attackDecay, opl.carrier.attackDecay] == [patch[4], patch[5]])
    #expect([opl.modulator.sustainRelease, opl.carrier.sustainRelease] == [patch[6], patch[7]])
    #expect([opl.modulator.waveform, opl.carrier.waveform] == [patch[8], patch[9]])
    #expect(opl.feedbackConnection & 0x0F == patch[10])
    #expect(opl.isKeyOn)

    // The chip plays at F-number × 49716 / 2^(20 − block) Hz.
    let fNumber = Double(Int(opl.keyOnBlock & 3) << 8 | Int(opl.frequencyLow))
    let block = Int(opl.keyOnBlock >> 2 & 7)
    #expect(fNumber > 0)
    #expect(fNumber * 49_716 / Double(1 << (20 - block)) > 100)

    renderSeconds(module, 0.6)  // past the note off
    #expect(module.voices.first?.opl?.isKeyOn != true)
}

@Test func sampleVoicesHaveNoChipRegisters() throws {
    let module = try Module(data: Fixtures.modData)
    renderSeconds(module, 0.05)
    #expect(module.voices.allSatisfy { $0.opl == nil })
}
