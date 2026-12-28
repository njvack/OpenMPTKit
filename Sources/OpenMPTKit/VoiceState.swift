import Clibopenmpt

/// How a module's `VoiceState.period` values should be read.
public enum PitchMode: Int, Sendable, Hashable {
    /// `period` is 4 × the Amiga period; slides are linear in period
    /// (MOD, S3M, XM/IT with Amiga slides).
    case amigaPeriods = 0
    /// Linear slide table (e.g. XM linear frequency mode); `period` is a
    /// pitch index, not a hardware period.
    case linearPeriods = 1
    /// `period` holds a frequency in Hz (e.g. IT linear slides, MPTM).
    case frequencies = 2
}

/// One voice of libopenmpt's mixer, as captured at the start of a tick.
///
/// There is one voice per pattern channel, in channel order, followed by any
/// active NNA background voices (IT/MPTM/XM instruments). The values are
/// format-neutral; `frequency` means the same thing for every format, while
/// `period` depends on `ModuleInfo.pitchMode`.
public struct VoiceState: Sendable, Hashable {
    public struct Flags: OptionSet, Sendable, Hashable {
        public let rawValue: Int32
        public init(rawValue: Int32) { self.rawValue = rawValue }

        /// A sample or OPL voice is playing.
        public static let active = Flags(rawValue: OPENMPT_VOICE_ACTIVE)
        /// NNA background voice (not tied 1:1 to a pattern channel).
        public static let background = Flags(rawValue: OPENMPT_VOICE_BACKGROUND)
        public static let loop = Flags(rawValue: OPENMPT_VOICE_LOOP)
        public static let pingPongLoop = Flags(rawValue: OPENMPT_VOICE_PINGPONG_LOOP)
        /// The sustain loop is active; `loopStart`/`loopEnd` refer to it.
        public static let sustainLoop = Flags(rawValue: OPENMPT_VOICE_SUSTAIN_LOOP)
        /// Currently playing backwards (ping-pong or reverse).
        public static let backwards = Flags(rawValue: OPENMPT_VOICE_BACKWARDS)
        public static let sixteenBit = Flags(rawValue: OPENMPT_VOICE_16BIT)
        public static let stereo = Flags(rawValue: OPENMPT_VOICE_STEREO)
        /// Silenced, by the file or by `Player.setMutedChannels(_:)`.
        public static let muted = Flags(rawValue: OPENMPT_VOICE_MUTED)
        /// AdLib/OPL FM voice: there is no sample position.
        public static let opl = Flags(rawValue: OPENMPT_VOICE_OPL)
        public static let keyOff = Flags(rawValue: OPENMPT_VOICE_KEY_OFF)
        public static let noteFade = Flags(rawValue: OPENMPT_VOICE_NOTE_FADE)
        public static let surround = Flags(rawValue: OPENMPT_VOICE_SURROUND)
        /// Resonant filter active.
        public static let filter = Flags(rawValue: OPENMPT_VOICE_FILTER)
        /// Amiga LED low-pass filter active.
        public static let amigaFilter = Flags(rawValue: OPENMPT_VOICE_AMIGA_FILTER)
    }

    /// Mixer slot.
    public var slot: Int
    /// Pattern channel this voice belongs to (the parent channel for
    /// background voices), or nil if unknown.
    public var channel: Int?
    public var flags: Flags
    /// 1-based sample index, or nil.
    public var sample: Int?
    /// 1-based instrument index, or nil (sample mode or none).
    public var instrument: Int?
    /// Note number (1...128), or nil.
    public var note: Int?
    /// Raw period; see `PitchMode`.
    public var period: Int
    /// Playback rate in Hz. Comparable across all formats.
    public var frequency: Double
    /// Play position in sample frames, with fraction.
    public var position: Double
    /// Sample frames advanced per output frame.
    public var increment: Double
    /// Playable length in frames (end of the active loop when looping).
    public var length: Int
    public var loopStart: Int
    public var loopEnd: Int
    /// Full length of the sample in frames.
    public var sampleLength: Int
    /// Note volume, 0...256.
    public var volume: Int
    /// Volume after envelopes, fades and global volume, 0...16384.
    public var finalVolume: Int
    /// Panning, 0...256 (128 = centre).
    public var panning: Int
    /// Panning after envelopes and swing, 0...256.
    public var finalPanning: Int
    /// Channel volume, 0...64.
    public var channelVolume: Int
    /// Instrument fade-out volume, 0...65536.
    public var fadeout: Int
    public var volumeEnvelopePosition: Int
    public var panningEnvelopePosition: Int
    public var pitchEnvelopePosition: Int
    /// Mixer gains, 1.0 = 0 dB.
    public var leftGain: Float
    public var rightGain: Float
    public var vu: ChannelVU
    /// The sound chip's registers, if this is an AdLib/OPL voice.
    public var opl: OPLRegisters?

    public var isActive: Bool { flags.contains(.active) }

    init(_ c: openmpt_voice_state) {
        slot = Int(c.slot)
        channel = c.channel >= 0 ? Int(c.channel) : nil
        flags = Flags(rawValue: c.flags)
        sample = c.sample > 0 ? Int(c.sample) : nil
        instrument = c.instrument > 0 ? Int(c.instrument) : nil
        note = c.note > 0 ? Int(c.note) : nil
        period = Int(c.period)
        frequency = c.frequency
        position = c.position
        increment = c.increment
        length = Int(c.length)
        loopStart = Int(c.loop_start)
        loopEnd = Int(c.loop_end)
        sampleLength = Int(c.sample_length)
        volume = Int(c.volume)
        finalVolume = Int(c.final_volume)
        panning = Int(c.panning)
        finalPanning = Int(c.final_panning)
        channelVolume = Int(c.channel_volume)
        fadeout = Int(c.fadeout)
        volumeEnvelopePosition = Int(c.volume_envelope_position)
        panningEnvelopePosition = Int(c.panning_envelope_position)
        pitchEnvelopePosition = Int(c.pitch_envelope_position)
        leftGain = c.left_gain
        rightGain = c.right_gain
        vu = ChannelVU(left: c.vu_left, right: c.vu_right)
        opl = OPLRegisters(c)
    }
}
