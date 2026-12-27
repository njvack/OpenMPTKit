import Clibopenmpt

/// The format playback goes by: libopenmpt's `MOD_TYPE_*` bits
/// (`soundlib/Snd_defs.h`), for the formats that read effects differently.
struct ModuleFormat: OptionSet, Hashable {
    let rawValue: UInt32

    static let mod = ModuleFormat(rawValue: 0x01)
    static let s3m = ModuleFormat(rawValue: 0x02)
    static let xm = ModuleFormat(rawValue: 0x04)
    static let med = ModuleFormat(rawValue: 0x08)
    static let mtm = ModuleFormat(rawValue: 0x10)
    static let it = ModuleFormat(rawValue: 0x20)
    static let sixSixNine = ModuleFormat(rawValue: 0x40)
    static let ult = ModuleFormat(rawValue: 0x80)
    static let stm = ModuleFormat(rawValue: 0x100)
    static let dtm = ModuleFormat(rawValue: 0x400)
    static let amf = ModuleFormat(rawValue: 0x800)
    static let ams = ModuleFormat(rawValue: 0x1000)
    static let dsm = ModuleFormat(rawValue: 0x2000)
    static let mdl = ModuleFormat(rawValue: 0x4000)
    static let okt = ModuleFormat(rawValue: 0x8000)
    static let mid = ModuleFormat(rawValue: 0x1_0000)
    static let dmf = ModuleFormat(rawValue: 0x2_0000)
    static let ptm = ModuleFormat(rawValue: 0x4_0000)
    static let dbm = ModuleFormat(rawValue: 0x8_0000)
    static let mt2 = ModuleFormat(rawValue: 0x10_0000)
    static let amf0 = ModuleFormat(rawValue: 0x20_0000)
    static let psm = ModuleFormat(rawValue: 0x40_0000)
    static let j2b = ModuleFormat(rawValue: 0x80_0000)
    static let mptm = ModuleFormat(rawValue: 0x100_0000)
    static let imf = ModuleFormat(rawValue: 0x200_0000)
    static let digi = ModuleFormat(rawValue: 0x400_0000)
    static let stp = ModuleFormat(rawValue: 0x800_0000)
}

/// Turns libopenmpt's pattern commands into ``Effect``s.
///
/// libopenmpt gives commands the same number in every format when it loads a
/// file, but leaves parameters as they were. The rules here follow what
/// playback does with them in `soundlib/Snd_fx.cpp`; the format lists are the
/// ones it tests for.
struct EffectDecoder: Sendable, Hashable {
    let format: ModuleFormat
    /// Tempo effects set the speed instead (some MODs).
    let hasVBlankTiming: Bool

    init(format: ModuleFormat, hasVBlankTiming: Bool = false) {
        self.format = format
        self.hasVBlankTiming = hasVBlankTiming
    }

    private func isOne(of formats: ModuleFormat) -> Bool {
        !format.isDisjoint(with: formats)
    }

    // MARK: - Effect column

    /// Decode the effect column. `command` is one of `EffectCommand` in
    /// `soundlib/modcommand.h`. `nil` if the column is empty.
    func effect(command: UInt8, parameter: UInt8) -> Effect? {
        let value = Int(parameter)
        let high = value >> 4, low = value & 0x0F

        switch command {
        case 0:
            return nil
        case 1:
            return .arpeggio(first: high, second: low)
        case 2:
            return portamento(value, up: true)
        case 3:
            return portamento(value, up: false)
        case 4:
            return .tonePortamento(speed: value)
        case 5:
            return .vibrato(speed: high, depth: low)
        case 6:
            return .tonePortamentoAndVolumeSlide(volumeSlide(value))
        case 7:
            return .vibratoAndVolumeSlide(volumeSlide(value))
        case 8:
            return .tremolo(speed: high, depth: low)
        case 9:
            return panning(value)
        case 10:
            return .sampleOffset(frames: value << 8)
        case 11:
            return .volumeSlide(volumeSlide(value))
        case 12:
            return .jump(order: value)
        case 13:
            return .setVolume(min(value, 64))
        case 14:
            // Scream Tracker 3 ignores breaks past the end of a pattern.
            return format == .s3m && value >= 64 ? .other : .breakPattern(row: value)
        case 15:
            return .retrigger(interval: low, volume: retriggerVolume(high))
        case 16:
            if value == 0 {
                return .other
            }
            // Scream Tracker 2 keeps a fraction in the low digit.
            return .setSpeed(ticksPerRow: format == .stm ? max(high, 1) : value)
        case 17:
            return tempo(value)
        case 18:
            return .tremor(on: high, off: low)
        case 19:
            return extendedMOD(high, low)
        case 20:
            // S00 repeats the last S effect, whichever that was.
            return value == 0 && isOne(of: [.s3m, .it, .mptm]) ? .other : extendedS3M(high, low)
        case 21:
            return value > 64 ? .other : .setChannelVolume(value)
        case 22:
            return .channelVolumeSlide(channelVolumeSlide(value))
        case 23:
            return globalVolume(value)
        case 24:
            return .globalVolumeSlide(globalVolumeSlide(value))
        case 25:
            return .releaseNote(tick: format == .xm ? value : 0)
        case 26:
            return .fineVibrato(speed: high, depth: low)
        case 27:
            return .panbrello(speed: high, depth: low)
        case 28 where high == 1:
            return .extraFinePortamentoUp(speed: low)
        case 28 where high == 2:
            return .extraFinePortamentoDown(speed: low)
        case 29:
            return .panningSlide(panningSlide(value))
        case 30:
            return .setEnvelopePosition(tick: value)
        case 31:
            return .macro(parameter: value, isSmooth: false)
        case 32:
            return .macro(parameter: value, isSmooth: true)
        case 34:
            return .parameterExtension(value)
        default:
            return .other
        }
    }

    // MARK: - Volume column

    /// Decode the volume column. `command` is one of `VolumeCommand` in
    /// `soundlib/modcommand.h`. `nil` if the column is empty.
    func volumeEffect(command: UInt8, value: UInt8) -> Effect? {
        let value = Int(value)
        // FastTracker 2's volume column doesn't remember values.
        let zeroSlide = format == .xm ? Effect.VolumeSlide.nothing : .repeatLast

        switch command {
        case 0:
            return nil
        case 1:
            return .setVolume(min(value, 64))
        case 2:
            return .setPanning(min(value, 64) * 4)
        case 3:
            return .volumeSlide(value == 0 ? zeroSlide : .up(value))
        case 4:
            return .volumeSlide(value == 0 ? zeroSlide : .down(value))
        case 5:
            return .volumeSlide(value == 0 ? zeroSlide : .fineUp(value))
        case 6:
            return .volumeSlide(value == 0 ? zeroSlide : .fineDown(value))
        case 7:
            return .vibrato(speed: value, depth: 0)
        case 8:
            return .vibrato(speed: 0, depth: value)
        case 9:
            return .panningSlide(.left(value))
        case 10:
            return .panningSlide(.right(value))
        case 11:
            return .tonePortamento(speed: volumeColumnTonePortamentoSpeed(value))
        case 12:
            return .portamentoUp(speed: value * 4)
        case 13:
            return .portamentoDown(speed: value * 4)
        case 14 where value == 2 || value == 3:
            return .setPlayDirection(isBackwards: value == 3)
        default:
            return .other
        }
    }

    private func volumeColumnTonePortamentoSpeed(_ value: Int) -> Int {
        let usesImpulseTrackerTable: ModuleFormat = [
            .it, .mptm, .ams, .dmf, .dbm, .imf, .psm, .j2b, .ult, .okt, .mt2, .mdl,
        ]
        guard isOne(of: usesImpulseTrackerTable) else {
            return value * 16
        }
        let speeds = [0, 1, 4, 8, 16, 32, 64, 96, 128]
        let index = value & 0x0F
        return index < speeds.count ? speeds[index] : 255
    }

    // MARK: - Parameters

    private func portamento(_ value: Int, up: Bool) -> Effect {
        let separatesFineSlides: ModuleFormat = [.mod, .xm, .mt2, .med, .amf0, .digi, .stp, .dtm]
        let low = value & 0x0F
        if value >= 0xE0, !isOne(of: separatesFineSlides) {
            if value >= 0xF0, low != 0 {
                return up ? .finePortamentoUp(speed: low) : .finePortamentoDown(speed: low)
            }
            if format != .dbm {
                guard low != 0 else {
                    return .other
                }
                return up ? .extraFinePortamentoUp(speed: low) : .extraFinePortamentoDown(speed: low)
            }
        }
        return up ? .portamentoUp(speed: value) : .portamentoDown(speed: value)
    }

    private func volumeSlide(_ value: Int) -> Effect.VolumeSlide {
        let high = value >> 4, low = value & 0x0F
        if value == 0 {
            return format == .mod ? .nothing : .repeatLast
        }
        if isOne(of: [.mod, .xm, .mt2, .med, .digi, .stp, .dtm]) {
            return high != 0 ? .up(high) : .down(low)
        }
        if format != .amf0 {
            if low == 0x0F, high != 0 {
                return .fineUp(high)
            }
            if high == 0x0F, low != 0 {
                return .fineDown(low)
            }
        }
        if low == 0 {
            return .up(high)
        }
        return high != 0 && isOne(of: [.it, .mptm]) ? .nothing : .down(low)
    }

    private func channelVolumeSlide(_ value: Int) -> Effect.VolumeSlide {
        let high = value >> 4, low = value & 0x0F
        if value == 0 {
            return .repeatLast
        }
        if low == 0x0F, high != 0 {
            return .fineUp(high)
        }
        if high == 0x0F, low != 0 {
            return .fineDown(low)
        }
        if low == 0 {
            return .up(high)
        }
        return high != 0 && isOne(of: [.it, .mptm, .j2b, .dbm]) ? .nothing : .down(low)
    }

    private func globalVolume(_ value: Int) -> Effect {
        let countsTo128: ModuleFormat = [.it, .mptm, .imf, .j2b, .mid, .ams, .dbm, .ptm, .mdl, .dtm]
        let volume = isOne(of: countsTo128) ? value : value * 2
        if volume > 128 {
            return isOne(of: [.it, .mptm, .s3m]) ? .other : .setGlobalVolume(128)
        }
        return .setGlobalVolume(volume)
    }

    private func globalVolumeSlide(_ value: Int) -> Effect.VolumeSlide {
        let high = value >> 4, low = value & 0x0F
        let slidesIn128ths = isOne(of: [.it, .mptm, .imf, .j2b, .mid, .ams, .dbm])
        let scale = slidesIn128ths ? 1 : 2
        if value == 0 {
            return .repeatLast
        }
        if isOne(of: [.xm, .mt2]) {
            return high != 0 ? .up(high * scale) : .down(low * scale)
        }
        if low == 0x0F, high != 0 {
            return .fineUp(high * scale)
        }
        if high == 0x0F, low != 0 {
            return .fineDown(low * scale)
        }
        if high == 0 {
            return .down(low * scale)
        }
        return low != 0 && slidesIn128ths ? .nothing : .up(high * scale)
    }

    private func panning(_ value: Int) -> Effect {
        guard isOne(of: [.s3m, .dsm, .amf0, .amf, .mtm]) else {
            return .setPanning(value)
        }
        if value <= 0x80 {
            return .setPanning(value * 2)
        }
        return value == 0xA4 ? .setSurround(true) : .other
    }

    /// 4-bit panning, scaled as playback does.
    private func coarsePanning(_ value: Int) -> Effect {
        .setPanning((value * 256 + 8) / 15)
    }

    private func panningSlide(_ value: Int) -> Effect.PanningSlide {
        let high = value >> 4, low = value & 0x0F
        if value == 0 {
            return .repeatLast
        }
        if isOne(of: [.xm, .mt2]) {
            return high != 0 ? .right(high) : .left(low)
        }
        if low == 0x0F, high != 0 {
            return .fineLeft(high)
        }
        if high == 0x0F, low != 0 {
            return .fineRight(low)
        }
        if low == 0 {
            return .left(high)
        }
        return high != 0 && isOne(of: [.it, .mptm]) ? .nothing : .right(low)
    }

    private func retriggerVolume(_ value: Int) -> Effect.RetriggerVolume {
        switch value {
        case 1...5: .add(-(1 << (value - 1)))
        case 6: .multiply(by: 0.625)
        case 7: .multiply(by: 0.5)
        case 9...13: .add(1 << (value - 9))
        case 14: .multiply(by: 1.5)
        case 15: .multiply(by: 2)
        default: .unchanged
        }
    }

    private func tempo(_ value: Int) -> Effect {
        if hasVBlankTiming {
            return value == 0 ? .other : .setSpeed(ticksPerRow: value)
        }
        let lowest = isOne(of: [.mdl, .med, .xm, .mod]) ? 1 : 0x20
        if value == 0 || value >= lowest {
            return .setTempo(value)
        }
        return .tempoSlide(value >= 0x10 ? value - 0x10 : -value)
    }

    private func waveform(_ value: Int) -> (Effect.Waveform, restarts: Bool) {
        (Effect.Waveform(rawValue: value & 0x03) ?? .sine, value & 0x04 == 0)
    }

    /// Impulse Tracker plays waveforms it doesn't know as a sine.
    private func s3mWaveform(_ value: Int) -> Effect.Waveform {
        Effect.Waveform(rawValue: format == .s3m ? value & 0x03 : value) ?? .sine
    }

    // MARK: - Extended effects

    /// `Exy` in MOD and XM.
    private func extendedMOD(_ command: Int, _ value: Int) -> Effect {
        // Only FastTracker 2 remembers the last fine volume slide.
        let zeroSlide = isOne(of: [.xm, .mt2]) ? Effect.VolumeSlide.repeatLast : .nothing

        switch command {
        case 0x0:
            return .setAmigaFilter(value & 1 == 0)
        case 0x1:
            return .finePortamentoUp(speed: value)
        case 0x2:
            return .finePortamentoDown(speed: value)
        case 0x3:
            return .setGlissando(value != 0)
        case 0x4:
            let (waveform, restarts) = waveform(value)
            return .setVibratoWaveform(waveform, restarts: restarts)
        case 0x5:
            if format == .mtm {
                return .other
            }
            // A signed digit in ProTracker, counted from 8 in FastTracker 2.
            let isSigned = isOne(of: [.mod, .digi, .amf0, .med])
            return .setFinetune(isSigned ? (value < 8 ? value : value - 16) : value - 8)
        case 0x6:
            return value == 0 ? .setPatternLoopStart : .loopPattern(count: value)
        case 0x7:
            let (waveform, restarts) = waveform(value)
            return .setTremoloWaveform(waveform, restarts: restarts)
        case 0x8:
            return coarsePanning(value)
        case 0x9:
            return .retrigger(interval: value, volume: .unchanged)
        case 0xA:
            return .volumeSlide(value == 0 ? zeroSlide : .fineUp(value))
        case 0xB:
            return .volumeSlide(value == 0 ? zeroSlide : .fineDown(value))
        case 0xC:
            return .cutNote(tick: value)
        case 0xD:
            // MultiTracker restarts the note instead of delaying it.
            return format == .mtm ? .retrigger(interval: value, volume: .unchanged) : .delayNote(tick: value)
        case 0xE:
            return .delayPattern(rows: value)
        default:
            return format == .mod ? .invertLoop(speed: value) : .selectMacro(value)
        }
    }

    /// `Sxy` in S3M and IT.
    private func extendedS3M(_ command: Int, _ value: Int) -> Effect {
        let isImpulseTracker = isOne(of: [.it, .mptm])

        switch command {
        case 0x1:
            return .setGlissando(value != 0)
        case 0x2:
            return format == .sixSixNine ? .other : .setFinetune(value - 8)
        case 0x3:
            return .setVibratoWaveform(s3mWaveform(value), restarts: true)
        case 0x4:
            return .setTremoloWaveform(s3mWaveform(value), restarts: true)
        case 0x5:
            return .setPanbrelloWaveform(s3mWaveform(value))
        case 0x6:
            return .extendRow(ticks: value)
        case 0x7:
            return instrumentControl(value)
        case 0x8:
            return coarsePanning(value)
        case 0x9 where value <= 1:
            return .setSurround(value == 1)
        case 0x9 where value >= 0xE:
            return .setPlayDirection(isBackwards: value == 0xF)
        case 0xA:
            return .highSampleOffset(frames: value << 16)
        case 0xB:
            return value == 0 ? .setPatternLoopStart : .loopPattern(count: value)
        case 0xC, 0xD:
            // Impulse Tracker reads tick 0 as 1; Scream Tracker 3 ignores it.
            if value == 0, format == .s3m {
                return .other
            }
            let tick = value == 0 && isImpulseTracker ? 1 : value
            return command == 0xC ? .cutNote(tick: tick) : .delayNote(tick: tick)
        case 0xE:
            return .delayPattern(rows: value)
        case 0xF:
            return format == .s3m ? .other : .selectMacro(value)
        default:
            return .other
        }
    }

    /// `S7x` in IT.
    private func instrumentControl(_ value: Int) -> Effect {
        switch value {
        case 0x0: .endBackgroundNotes(.cut)
        case 0x1: .endBackgroundNotes(.release)
        case 0x2: .endBackgroundNotes(.fade)
        case 0x3: .setNewNoteAction(.cut)
        case 0x4: .setNewNoteAction(.continue)
        case 0x5: .setNewNoteAction(.release)
        case 0x6: .setNewNoteAction(.fade)
        case 0x7, 0x8: .setEnvelope(.volume, isEnabled: value == 0x8)
        case 0x9, 0xA: .setEnvelope(.panning, isEnabled: value == 0xA)
        case 0xB, 0xC: .setEnvelope(.pitch, isEnabled: value == 0xC)
        default: .other
        }
    }
}

extension Module {
    /// How this module's effects are to be read. Doesn't change after loading.
    var effectDecoder: EffectDecoder {
        var traits = openmpt_format_traits()
        _ = openmpt_module_get_format_traits(handle, &traits)
        return EffectDecoder(format: ModuleFormat(rawValue: traits.type), hasVBlankTiming: traits.vblank_timing != 0)
    }
}
