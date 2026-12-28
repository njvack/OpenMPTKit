import Clibopenmpt

/// The registers of one voice of the OPL3 sound chip (AdLib, Sound Blaster),
/// as last written.
///
/// libopenmpt plays AdLib instruments on an emulated chip, so unlike the rest
/// of `VoiceState` these are real register values.
public struct OPLRegisters: Sendable, Hashable {
    /// Each voice is two operators: the modulator and the carrier it bends.
    public struct Operator: Sendable, Hashable {
        /// `0x20`: tremolo, vibrato, sustain, key scaling, frequency multiplier.
        public let characteristics: UInt8
        /// `0x40`: key scale level and attenuation (0 is loudest).
        public let level: UInt8
        /// `0x60`
        public let attackDecay: UInt8
        /// `0x80`
        public let sustainRelease: UInt8
        /// `0xE0`
        public let waveform: UInt8
    }

    /// Which of the chip's 18 voices this is, 0-based. Voices 9 and up are in
    /// the second register bank, `0x100` higher.
    public let voice: Int
    public let modulator: Operator
    public let carrier: Operator
    /// `0xA0`: the low 8 bits of the F-number.
    public let frequencyLow: UInt8
    /// `0xB0`: key-on, block (octave) and the F-number's high 2 bits.
    public let keyOnBlock: UInt8
    /// `0xC0`: left and right output, feedback, connection.
    public let feedbackConnection: UInt8

    /// Whether the note is held, rather than released.
    public var isKeyOn: Bool { keyOnBlock & 0x20 != 0 }

    /// `nil` if the voice isn't on the chip.
    init?(_ c: openmpt_voice_state) {
        guard c.opl_voice >= 0 else {
            return nil
        }
        let r = c.opl_registers
        voice = Int(c.opl_voice)
        modulator = Operator(characteristics: r.0, level: r.2, attackDecay: r.4, sustainRelease: r.6, waveform: r.8)
        carrier = Operator(characteristics: r.1, level: r.3, attackDecay: r.5, sustainRelease: r.7, waveform: r.9)
        frequencyLow = r.10
        keyOnBlock = r.11
        feedbackConnection = r.12
    }
}
