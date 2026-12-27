/// What one channel does on one row of a pattern.
public struct PatternCell: Sendable, Hashable {
    /// What's in the note column.
    public enum Note: Sendable, Hashable {
        /// Play a note, numbered like `VoiceState.note` (1...128; 61 is
        /// middle C).
        case on(Int)
        /// Release the note: leave its sustain loop and envelopes.
        case off
        /// Silence the note at once.
        case cut
        /// Fade the note out.
        case fade
        /// Not a note: sets a plugin parameter (MPTM). `instrument` is the
        /// plugin, and there are no effects.
        case pluginParameter
    }

    public let note: Note?
    /// 1-based instrument, or sample if the module has no instruments.
    public let instrument: Int?
    /// The volume column. A plain volume is `.setVolume`.
    public let volumeEffect: Effect?
    public let effect: Effect?

    public var isEmpty: Bool { self == .empty }

    public static let empty = PatternCell(note: nil, instrument: nil, volumeEffect: nil, effect: nil)

    public init(note: Note?, instrument: Int?, volumeEffect: Effect?, effect: Effect?) {
        self.note = note
        self.instrument = instrument
        self.volumeEffect = volumeEffect
        self.effect = effect
    }
}

extension PatternCell.Note {
    /// `raw` is a note as in `soundlib/modcommand.h`.
    init?(raw: UInt8) {
        switch raw {
        case 1...128: self = .on(Int(raw))
        case 0xFF: self = .off
        case 0xFE: self = .cut
        case 0xFD: self = .fade
        case 0xFB, 0xFC: self = .pluginParameter
        default: return nil
        }
    }
}

extension Module {
    /// One cell of a pattern, decoded. Empty if there is no such cell.
    public func cell(pattern: Int, row: Int, channel: Int) -> PatternCell {
        cell(pattern: pattern, row: row, channel: channel, decoder: effectDecoder)
    }

    func cell(pattern: Int, row: Int, channel: Int, decoder: EffectDecoder) -> PatternCell {
        func raw(_ field: CellField) -> UInt8 {
            cellRaw(pattern: pattern, row: row, channel: channel, field: field)
        }
        let note = PatternCell.Note(raw: raw(.note))
        let instrument = raw(.instrument)
        // Plugin parameters use the effect columns for plain numbers.
        let hasEffects = note != .pluginParameter
        return PatternCell(
            note: note,
            instrument: instrument > 0 ? Int(instrument) : nil,
            volumeEffect: hasEffects ? decoder.volumeEffect(command: raw(.volumeEffect), value: raw(.volume)) : nil,
            effect: hasEffects ? decoder.effect(command: raw(.effect), parameter: raw(.parameter)) : nil
        )
    }
}
