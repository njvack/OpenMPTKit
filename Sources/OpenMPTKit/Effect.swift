/// What a pattern effect does, whatever letter or number its format writes it
/// with. MOD's `A04`, S3M's `D04` and IT's `D04` are all
/// `.volumeSlide(.down(4))`.
///
/// Values are the ones in the pattern. A value of 0 usually means "the same
/// as last time on this channel" in S3M, XM and IT; in MOD most effects do
/// nothing with it. `0` in the pattern stays `0` here, because what it repeats
/// is only known while playing. For the live result, see ``VoiceState``.
///
/// The tracker's own notation (`A04`) is available from
/// `ModuleInfo.cellFormatted(pattern:row:channel:field:)`.
public enum Effect: Sendable, Hashable {
    // MARK: Pitch

    /// Cycle quickly between the note and the notes `first` and `second`
    /// semitones above it.
    case arpeggio(first: Int, second: Int)
    /// Slide the pitch up on every tick but the first.
    case portamentoUp(speed: Int)
    case portamentoDown(speed: Int)
    /// Change the pitch once, on the first tick, by what a normal slide of
    /// this speed does in one tick.
    case finePortamentoUp(speed: Int)
    case finePortamentoDown(speed: Int)
    /// Like the fine portamentos, but a quarter as far.
    case extraFinePortamentoUp(speed: Int)
    case extraFinePortamentoDown(speed: Int)
    /// Slide towards the note in this cell instead of playing it.
    case tonePortamento(speed: Int)
    case vibrato(speed: Int, depth: Int)
    /// A vibrato a quarter as deep.
    case fineVibrato(speed: Int, depth: Int)
    /// Whether tone portamentos move in semitone steps.
    case setGlissando(Bool)
    /// Detune by eighths of a semitone, -8...7.
    case setFinetune(Int)

    // MARK: Volume

    /// Set the note's volume, 0...64.
    case setVolume(Int)
    /// In steps of `setVolume`.
    case volumeSlide(VolumeSlide)
    /// Keep a tone portamento going while sliding the volume.
    case tonePortamentoAndVolumeSlide(VolumeSlide)
    /// Keep a vibrato going while sliding the volume.
    case vibratoAndVolumeSlide(VolumeSlide)
    case tremolo(speed: Int, depth: Int)
    /// Switch the sound on and off. Most formats add one tick to both values.
    case tremor(on: Int, off: Int)
    /// Set the volume of everything on this channel, 0...64.
    case setChannelVolume(Int)
    /// In steps of `setChannelVolume`.
    case channelVolumeSlide(VolumeSlide)
    /// Set the volume of the whole song, 0...128. Formats that count to 64
    /// are scaled.
    case setGlobalVolume(Int)
    /// In steps of `setGlobalVolume`.
    case globalVolumeSlide(VolumeSlide)

    // MARK: Panning

    /// Set the panning, 0...256 (128 = centre), like `VoiceState.panning`.
    /// Formats with fewer steps are scaled.
    case setPanning(Int)
    case panningSlide(PanningSlide)
    case panbrello(speed: Int, depth: Int)
    case setSurround(Bool)

    // MARK: Notes and samples

    /// Start the note's sample this many frames in.
    case sampleOffset(frames: Int)
    /// Add this many frames to the sample offsets that follow on the channel.
    case highSampleOffset(frames: Int)
    /// Restart the note every `interval` ticks, changing its volume each time.
    case retrigger(interval: Int, volume: RetriggerVolume)
    /// Silence the note at this tick.
    case cutNote(tick: Int)
    /// Hold back everything in the cell until this tick.
    case delayNote(tick: Int)
    /// Release the note at this tick.
    case releaseNote(tick: Int)
    case setEnvelopePosition(tick: Int)
    case setPlayDirection(isBackwards: Bool)
    /// Act on this channel's notes that still sound in the background.
    case endBackgroundNotes(NoteEnding)
    /// What the current note does when the next one starts.
    case setNewNoteAction(NewNoteAction)
    case setEnvelope(Envelope, isEnabled: Bool)
    /// Gradually flip the looped part of the sample, byte by byte (MOD).
    case invertLoop(speed: Int)

    // MARK: Waveforms

    /// - Parameter restarts: Whether the waveform starts over with each note.
    case setVibratoWaveform(Waveform, restarts: Bool)
    case setTremoloWaveform(Waveform, restarts: Bool)
    case setPanbrelloWaveform(Waveform)

    // MARK: Song

    /// Set the number of ticks per row.
    case setSpeed(ticksPerRow: Int)
    case setTempo(Int)
    /// Raise (or, if negative, lower) the tempo on every tick but the first.
    case tempoSlide(Int)
    /// Continue at another place in the order list after this row.
    case jump(order: Int)
    /// Continue at this row of the next order after this row.
    case breakPattern(row: Int)
    /// Where the next `loopPattern` on this channel goes back to.
    case setPatternLoopStart
    /// Go back to the loop start this many times.
    case loopPattern(count: Int)
    /// Hold this row for as long as this many more rows.
    case delayPattern(rows: Int)
    /// Hold this row for this many more ticks.
    case extendRow(ticks: Int)

    // MARK: Filters and macros

    /// Switch the Amiga's low-pass filter for all channels.
    case setAmigaFilter(Bool)
    /// Choose which macro `macro` runs.
    case selectMacro(Int)
    /// Run a MIDI macro, by default setting the filter cutoff. Smooth ones
    /// move to the new value over the row.
    case macro(parameter: Int, isSmooth: Bool)

    /// Adds lower digits to the parameter of the effect in the row above
    /// (OpenMPT's `#xx`). That effect's own value doesn't include them.
    case parameterExtension(Int)

    /// An effect without a case of its own, or with a parameter that the
    /// format ignores. Read it with `ModuleInfo.cellRaw`.
    case other
}

extension Effect {
    public enum VolumeSlide: Sendable, Hashable {
        /// Louder on every tick but the first.
        case up(Int)
        case down(Int)
        /// Louder once, on the first tick.
        case fineUp(Int)
        case fineDown(Int)
        /// Written as 0: repeats this channel's last slide.
        case repeatLast
        /// Does nothing: written as 0 in a MOD, or in both directions at once
        /// in an IT.
        case nothing
    }

    /// Amounts are steps of 1/64 of the way from left to right, or 1/256 in
    /// XM.
    public enum PanningSlide: Sendable, Hashable {
        /// Moves on every tick but the first.
        case left(Int)
        case right(Int)
        /// Moves once, on the first tick.
        case fineLeft(Int)
        case fineRight(Int)
        /// Written as 0: repeats this channel's last slide.
        case repeatLast
        /// Does nothing: written in both directions at once in an IT.
        case nothing
    }

    /// How a retriggered note's volume changes each time.
    public enum RetriggerVolume: Sendable, Hashable {
        case unchanged
        /// Add this many steps of `setVolume`; can be negative.
        case add(Int)
        case multiply(by: Double)
    }

    public enum NoteEnding: Sendable, Hashable {
        case cut, release, fade
    }

    public enum NewNoteAction: Sendable, Hashable {
        case cut, `continue`, release, fade
    }

    public enum Envelope: Sendable, Hashable {
        case volume, panning, pitch
    }

    public enum Waveform: Int, Sendable, Hashable {
        case sine, rampDown, square, random
    }
}
