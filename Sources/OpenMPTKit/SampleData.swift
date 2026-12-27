import Clibopenmpt

/// One sample's waveform, with its loop points.
///
/// Frame numbers match the ones in ``VoiceState``: to draw a playhead, mark
/// `VoiceState.position` on the sample numbered `VoiceState.sample`.
public struct SampleData: Sendable, Hashable {
    /// A stretch of the sample that repeats.
    public struct Loop: Sendable, Hashable {
        public let frames: Range<Int>
        /// Plays forwards and backwards in turn, instead of jumping back to
        /// the start.
        public let isPingPong: Bool

        public init(frames: Range<Int>, isPingPong: Bool) {
            self.frames = frames
            self.isPingPong = isPingPong
        }
    }

    /// The waveform, -1...1: one array for a mono sample, left and right for
    /// a stereo one. All have `length` elements.
    public let channels: [[Float]]
    /// Bits per value in the loaded module, 8 or 16.
    public let bitDepth: Int
    /// Frames per second when the sample plays at middle C.
    /// `VoiceState.frequency` is the rate it is playing at now.
    public let middleCRate: Double
    public let loop: Loop?
    /// A loop that plays only until the note is released (IT and MPTM).
    public let sustainLoop: Loop?

    /// Length in frames.
    public var length: Int { channels.first?.count ?? 0 }

    public init(channels: [[Float]], bitDepth: Int, middleCRate: Double, loop: Loop? = nil, sustainLoop: Loop? = nil) {
        self.channels = channels
        self.bitDepth = bitDepth
        self.middleCRate = middleCRate
        self.loop = loop
        self.sustainLoop = sustainLoop
    }
}

extension Module {
    /// The waveform of a sample, copied out of the module. `nil` if there is
    /// no such sample, or it has no waveform: many modules use empty samples
    /// for their text, and OPL instruments are synthesized.
    ///
    /// - Parameter sample: 1-based, like `VoiceState.sample`.
    public func sampleData(_ sample: Int) -> SampleData? {
        guard let number = Int32(exactly: sample) else {
            return nil
        }
        var info = openmpt_sample_info()
        guard openmpt_module_get_sample_info(handle, number, &info) != 0 else {
            return nil
        }
        let length = Int(info.length)
        let channels = (0..<info.channels).map { channel in
            [Float](unsafeUninitializedCapacity: length) { buffer, count in
                count = Int(openmpt_module_read_sample_data(handle, number, channel, buffer.baseAddress, info.length))
            }
        }

        func loop(_ start: Int32, _ end: Int32, enabled: Int32, pingPong: Int32) -> SampleData.Loop? {
            guard info.flags & enabled != 0, start >= 0, start < end, end <= info.length else {
                return nil
            }
            return SampleData.Loop(frames: Int(start)..<Int(end), isPingPong: info.flags & pingPong != 0)
        }
        return SampleData(
            channels: channels,
            bitDepth: Int(info.bits),
            middleCRate: Double(info.rate),
            loop: loop(info.loop_start, info.loop_end, enabled: OPENMPT_SAMPLE_LOOP, pingPong: OPENMPT_SAMPLE_PINGPONG_LOOP),
            sustainLoop: loop(
                info.sustain_start, info.sustain_end,
                enabled: OPENMPT_SAMPLE_SUSTAIN, pingPong: OPENMPT_SAMPLE_PINGPONG_SUSTAIN
            )
        )
    }
}
