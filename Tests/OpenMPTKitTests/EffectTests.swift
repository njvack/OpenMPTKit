import Foundation
import Testing
@testable import OpenMPTKit

// libopenmpt's numbers for the effects tested here (`EffectCommand` in
// soundlib/modcommand.h).
private enum Command {
    static let portamentoUp: UInt8 = 2
    static let portamentoDown: UInt8 = 3
    static let panning8: UInt8 = 9
    static let volumeSlide: UInt8 = 11
    static let patternBreak: UInt8 = 14
    static let retrigger: UInt8 = 15
    static let speed: UInt8 = 16
    static let tempo: UInt8 = 17
    static let extendedMOD: UInt8 = 19
    static let extendedS3M: UInt8 = 20
    static let channelVolumeSlide: UInt8 = 22
    static let globalVolume: UInt8 = 23
    static let globalVolumeSlide: UInt8 = 24
    static let panningSlide: UInt8 = 29
}

private func decode(_ format: ModuleFormat, _ command: UInt8, _ parameter: UInt8) -> Effect? {
    EffectDecoder(format: format).effect(command: command, parameter: parameter)
}

// MARK: - The same parameter in different formats

@Test func volumeSlideDependsOnFormat() {
    func slide(_ format: ModuleFormat, _ parameter: UInt8) -> Effect.VolumeSlide? {
        guard case .volumeSlide(let slide) = decode(format, Command.volumeSlide, parameter) else {
            return nil
        }
        return slide
    }
    for format in [ModuleFormat.mod, .xm] {
        #expect(slide(format, 0x40) == .up(4))
        #expect(slide(format, 0x04) == .down(4))
        #expect(slide(format, 0xF1) == .up(15))
        #expect(slide(format, 0x1F) == .up(1))
        #expect(slide(format, 0x24) == .up(2))
    }
    for format in [ModuleFormat.s3m, .it, .mptm] {
        #expect(slide(format, 0x40) == .up(4))
        #expect(slide(format, 0x04) == .down(4))
        #expect(slide(format, 0xF1) == .fineDown(1))
        #expect(slide(format, 0x1F) == .fineUp(1))
        #expect(slide(format, 0xFF) == .fineUp(15))
        #expect(slide(format, 0xF0) == .up(15))
        #expect(slide(format, 0x0F) == .down(15))
    }
    #expect(slide(.s3m, 0x24) == .down(4))
    #expect(slide(.it, 0x24) == .nothing)
    #expect(slide(.mod, 0) == .nothing)
    #expect(slide(.xm, 0) == .repeatLast)
    #expect(slide(.it, 0) == .repeatLast)
}

@Test func portamentoIsFineOnlyWhereTheFormatSaysSo() {
    #expect(decode(.mod, Command.portamentoUp, 0xF2) == .portamentoUp(speed: 0xF2))
    #expect(decode(.xm, Command.portamentoDown, 0xE2) == .portamentoDown(speed: 0xE2))
    #expect(decode(.s3m, Command.portamentoUp, 0xF2) == .finePortamentoUp(speed: 2))
    #expect(decode(.it, Command.portamentoDown, 0xF2) == .finePortamentoDown(speed: 2))
    #expect(decode(.it, Command.portamentoDown, 0xE2) == .extraFinePortamentoDown(speed: 2))
    #expect(decode(.it, Command.portamentoUp, 0xDF) == .portamentoUp(speed: 0xDF))
    #expect(decode(.it, Command.portamentoUp, 0xF0) == .other)
    #expect(decode(.dbm, Command.portamentoUp, 0xF2) == .finePortamentoUp(speed: 2))
    #expect(decode(.dbm, Command.portamentoUp, 0xE2) == .portamentoUp(speed: 0xE2))
}

@Test func globalVolumeIsScaledTo128() {
    #expect(decode(.s3m, Command.globalVolume, 64) == .setGlobalVolume(128))
    #expect(decode(.xm, Command.globalVolume, 32) == .setGlobalVolume(64))
    #expect(decode(.xm, Command.globalVolume, 200) == .setGlobalVolume(128))
    #expect(decode(.it, Command.globalVolume, 128) == .setGlobalVolume(128))
    #expect(decode(.it, Command.globalVolume, 129) == .other)
    #expect(decode(.xm, Command.globalVolumeSlide, 0x20) == .globalVolumeSlide(.up(4)))
    #expect(decode(.it, Command.globalVolumeSlide, 0x20) == .globalVolumeSlide(.up(2)))
    #expect(decode(.it, Command.globalVolumeSlide, 0xF2) == .globalVolumeSlide(.fineDown(2)))
    #expect(decode(.it, Command.channelVolumeSlide, 0x2F) == .channelVolumeSlide(.fineUp(2)))
}

@Test func panningIsScaledTo256() {
    #expect(decode(.xm, Command.panning8, 0x80) == .setPanning(128))
    #expect(decode(.s3m, Command.panning8, 0x40) == .setPanning(128))
    #expect(decode(.s3m, Command.panning8, 0x80) == .setPanning(256))
    #expect(decode(.s3m, Command.panning8, 0xA4) == .setSurround(true))
    #expect(decode(.s3m, Command.panning8, 0x90) == .other)
    #expect(decode(.it, Command.extendedS3M, 0x80) == .setPanning(0))
    #expect(decode(.it, Command.extendedS3M, 0x8F) == .setPanning(256))
}

/// XM and IT write panning slides the opposite way around.
@Test func panningSlideDirectionDependsOnFormat() {
    #expect(decode(.xm, Command.panningSlide, 0x20) == .panningSlide(.right(2)))
    #expect(decode(.xm, Command.panningSlide, 0x02) == .panningSlide(.left(2)))
    #expect(decode(.it, Command.panningSlide, 0x20) == .panningSlide(.left(2)))
    #expect(decode(.it, Command.panningSlide, 0x02) == .panningSlide(.right(2)))
    #expect(decode(.it, Command.panningSlide, 0x2F) == .panningSlide(.fineLeft(2)))
    #expect(decode(.it, Command.panningSlide, 0xF2) == .panningSlide(.fineRight(2)))
}

@Test func tempoAndSpeed() {
    #expect(decode(.mod, Command.tempo, 125) == .setTempo(125))
    #expect(decode(.it, Command.tempo, 125) == .setTempo(125))
    #expect(decode(.it, Command.tempo, 0x13) == .tempoSlide(3))
    #expect(decode(.it, Command.tempo, 0x03) == .tempoSlide(-3))
    #expect(decode(.mod, Command.speed, 6) == .setSpeed(ticksPerRow: 6))
    #expect(decode(.stm, Command.speed, 0x60) == .setSpeed(ticksPerRow: 6))
    let vblank = EffectDecoder(format: .mod, hasVBlankTiming: true)
    #expect(vblank.effect(command: Command.tempo, parameter: 125) == .setSpeed(ticksPerRow: 125))
}

@Test func patternBreakPastTheEndIsIgnoredInS3M() {
    #expect(decode(.s3m, Command.patternBreak, 64) == .other)
    #expect(decode(.it, Command.patternBreak, 64) == .breakPattern(row: 64))
}

// MARK: - Extended effects

@Test func extendedMODEffects() {
    func effect(_ format: ModuleFormat, _ parameter: UInt8) -> Effect? {
        decode(format, Command.extendedMOD, parameter)
    }
    #expect(effect(.mod, 0x00) == .setAmigaFilter(true))
    #expect(effect(.mod, 0x01) == .setAmigaFilter(false))
    #expect(effect(.mod, 0x12) == .finePortamentoUp(speed: 2))
    #expect(effect(.mod, 0x46) == .setVibratoWaveform(.square, restarts: false))
    #expect(effect(.mod, 0x71) == .setTremoloWaveform(.rampDown, restarts: true))
    #expect(effect(.mod, 0x5F) == .setFinetune(-1))
    #expect(effect(.xm, 0x5F) == .setFinetune(7))
    #expect(effect(.mod, 0x60) == .setPatternLoopStart)
    #expect(effect(.mod, 0x63) == .loopPattern(count: 3))
    #expect(effect(.mod, 0x93) == .retrigger(interval: 3, volume: .unchanged))
    #expect(effect(.mod, 0xA0) == .volumeSlide(.nothing))
    #expect(effect(.xm, 0xA0) == .volumeSlide(.repeatLast))
    #expect(effect(.mod, 0xB2) == .volumeSlide(.fineDown(2)))
    #expect(effect(.mod, 0xC3) == .cutNote(tick: 3))
    #expect(effect(.mod, 0xD3) == .delayNote(tick: 3))
    #expect(effect(.mtm, 0xD3) == .retrigger(interval: 3, volume: .unchanged))
    #expect(effect(.mod, 0xE2) == .delayPattern(rows: 2))
    #expect(effect(.mod, 0xF2) == .invertLoop(speed: 2))
    #expect(effect(.xm, 0xF2) == .selectMacro(2))
}

@Test func extendedS3MEffects() {
    func effect(_ format: ModuleFormat, _ parameter: UInt8) -> Effect? {
        decode(format, Command.extendedS3M, parameter)
    }
    #expect(effect(.it, 0x00) == .other)
    #expect(effect(.it, 0x35) == .setVibratoWaveform(.sine, restarts: true))
    #expect(effect(.s3m, 0x35) == .setVibratoWaveform(.rampDown, restarts: true))
    #expect(effect(.it, 0x62) == .extendRow(ticks: 2))
    #expect(effect(.it, 0x70) == .endBackgroundNotes(.cut))
    #expect(effect(.it, 0x76) == .setNewNoteAction(.fade))
    #expect(effect(.it, 0x77) == .setEnvelope(.volume, isEnabled: false))
    #expect(effect(.it, 0x7C) == .setEnvelope(.pitch, isEnabled: true))
    #expect(effect(.it, 0x91) == .setSurround(true))
    #expect(effect(.it, 0x9F) == .setPlayDirection(isBackwards: true))
    #expect(effect(.it, 0xA2) == .highSampleOffset(frames: 131_072))
    #expect(effect(.it, 0xB0) == .setPatternLoopStart)
    #expect(effect(.it, 0xC0) == .cutNote(tick: 1))
    #expect(effect(.s3m, 0xC0) == .other)
    #expect(effect(.s3m, 0xD2) == .delayNote(tick: 2))
    #expect(effect(.it, 0xF1) == .selectMacro(1))
    #expect(effect(.s3m, 0xF1) == .other)
}

@Test func retriggerChangesVolume() {
    func volume(_ digit: UInt8) -> Effect? { decode(.it, Command.retrigger, digit << 4 | 3) }
    #expect(volume(0) == .retrigger(interval: 3, volume: .unchanged))
    #expect(volume(5) == .retrigger(interval: 3, volume: .add(-16)))
    #expect(volume(7) == .retrigger(interval: 3, volume: .multiply(by: 0.5)))
    #expect(volume(8) == .retrigger(interval: 3, volume: .unchanged))
    #expect(volume(9) == .retrigger(interval: 3, volume: .add(1)))
    #expect(volume(13) == .retrigger(interval: 3, volume: .add(16)))
    #expect(volume(15) == .retrigger(interval: 3, volume: .multiply(by: 2)))
}

@Test func volumeColumnEffects() {
    func effect(_ format: ModuleFormat, _ command: UInt8, _ value: UInt8) -> Effect? {
        EffectDecoder(format: format).volumeEffect(command: command, value: value)
    }
    #expect(effect(.it, 0, 0) == nil)
    #expect(effect(.it, 1, 40) == .setVolume(40))
    #expect(effect(.it, 2, 32) == .setPanning(128))
    #expect(effect(.it, 3, 5) == .volumeSlide(.up(5)))
    #expect(effect(.it, 3, 0) == .volumeSlide(.repeatLast))
    #expect(effect(.xm, 3, 0) == .volumeSlide(.nothing))
    #expect(effect(.it, 11, 3) == .tonePortamento(speed: 8))
    #expect(effect(.it, 11, 9) == .tonePortamento(speed: 255))
    #expect(effect(.xm, 11, 3) == .tonePortamento(speed: 48))
    #expect(effect(.it, 13, 5) == .portamentoDown(speed: 20))
}

/// Every command and parameter must decode without trapping.
@Test func decoderAcceptsAnything() {
    for format in [ModuleFormat.mod, .s3m, .xm, .it, .mptm, .mtm, .dbm, .amf0, []] {
        let decoder = EffectDecoder(format: format)
        for command in UInt8.min...UInt8.max {
            for parameter in UInt8.min...UInt8.max {
                #expect((decoder.effect(command: command, parameter: parameter) == nil) == (command == 0))
                #expect((decoder.volumeEffect(command: command, value: parameter) == nil) == (command == 0))
            }
        }
    }
}

// MARK: - Cells

@Test func cellsFromAMOD() throws {
    let info = try ModuleInfo(data: Fixtures.mod(orders: [0], patternCount: 1, effects: [
        .init(pattern: 0, row: 1, command: 0xA, parameter: 0x04),
        .init(pattern: 0, row: 3, command: 0xF, parameter: 0x05),
    ]))
    #expect(info.cells(pattern: 0, row: 0) == [
        .empty,
        PatternCell(note: .on(61), instrument: 1, volumeEffect: nil, effect: nil),
        .empty,
        .empty,
    ])
    #expect(info.cell(pattern: 0, row: 1, channel: 0).effect == .volumeSlide(.down(4)))
    #expect(info.cell(pattern: 0, row: 3, channel: 0).effect == .setSpeed(ticksPerRow: 5))
    #expect(info.cell(pattern: 9, row: 0, channel: 0).isEmpty)
    #expect(info.cell(pattern: 0, row: 64, channel: 0).isEmpty)
}

@Test func cellsFromAnS3M() throws {
    let info = try ModuleInfo(data: Fixtures.s3m(effects: [
        .init(row: 0, command: "D", parameter: 0xF1),
        .init(row: 1, command: "E", parameter: 0xF2),
        .init(row: 2, command: "S", parameter: 0xB2),
        .init(row: 3, command: "A", parameter: 3),
        .init(row: 4, command: "C", parameter: 0x12),  // decimal digits
    ]))
    let effects = (0..<5).map { info.cell(pattern: 0, row: $0, channel: 0).effect }
    #expect(effects == [
        .volumeSlide(.fineDown(1)), .finePortamentoDown(speed: 2), .loopPattern(count: 2), .setSpeed(ticksPerRow: 3),
        .breakPattern(row: 12),
    ])
}

@Test func formatIsTheOnePlaybackUses() throws {
    let formats: [(String, ModuleFormat)] = [
        ("test.mod", .mod), ("test.s3m", .s3m), ("test.xm", .xm), ("test.mptm", .mptm),
    ]
    for (name, format) in formats {
        #expect(try Module(url: Fixtures.vendoredModule(name)).effectDecoder.format == format)
    }
}

/// A cell is empty exactly when libopenmpt shows it as empty.
@Test(arguments: ["test.mod", "test.s3m", "test.xm", "test.mptm"])
func cellsAgreeWithFormattedText(name: String) throws {
    let info = try ModuleInfo(url: Fixtures.vendoredModule(name))
    for pattern in 0..<info.numPatterns {
        for row in 0..<max(info.rowsInPattern(pattern), 0) {
            for (channel, cell) in info.cells(pattern: pattern, row: row).enumerated() {
                func isBlank(_ field: Module.CellField) -> Bool {
                    info.cellFormatted(pattern: pattern, row: row, channel: channel, field: field)
                        .allSatisfy { ". ".contains($0) }
                }
                #expect((cell.note == nil) == isBlank(.note))
                if cell.note != .pluginParameter {
                    #expect((cell.instrument == nil) == isBlank(.instrument))
                    #expect((cell.effect == nil) == isBlank(.effect))
                    #expect((cell.volumeEffect == nil) == isBlank(.volumeEffect))
                }
            }
        }
    }
}
