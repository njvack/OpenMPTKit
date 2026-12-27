import Foundation
import Synchronization

/// Thread-safe, read-only view of a module's static content: metadata,
/// names, order list and pattern data.
///
/// `ModuleInfo` owns its own libopenmpt instance, separate from the one
/// that renders audio, so reading pattern data never races with playback.
/// Scalar metadata is captured at load; pattern queries go through a lock
/// that is only ever taken by non-real-time callers.
public final class ModuleInfo: Sendable {
    public let title: String
    public let artist: String
    /// Short format identifier, e.g. "mod", "xm", "it".
    public let type: String
    public let typeLong: String
    public let tracker: String
    public let date: String
    public let message: String

    public let numChannels: Int
    public let numSubsongs: Int
    public let sampleNames: [String]
    public let instrumentNames: [String]
    public let subsongNames: [String]
    /// Pattern index for each order. Negative or out-of-range values are
    /// separator / end-of-song markers.
    public let orders: [Int]
    public let numPatterns: Int
    /// Duration of the default subsong, in seconds.
    public let durationSeconds: Double
    /// How to interpret `VoiceState.period` for this module.
    public let pitchMode: PitchMode

    private let effectDecoder: EffectDecoder
    private let module: Mutex<Module>

    public convenience init(url: URL) throws {
        try self.init(data: try Data(contentsOf: url))
    }

    public convenience init(data: Data) throws {
        self.init(module: try Module(data: data))
    }

    init(module: sending Module) {
        title = module.title
        artist = module.artist
        type = module.type
        typeLong = module.typeLong
        tracker = module.tracker
        date = module.date
        message = module.message
        numChannels = module.numChannels
        numSubsongs = module.numSubsongs
        sampleNames = module.sampleNames
        instrumentNames = module.instrumentNames
        subsongNames = module.subsongNames
        orders = (0..<module.numOrders).map { module.patternForOrder($0) }
        numPatterns = module.numPatterns
        durationSeconds = module.durationSeconds
        pitchMode = module.pitchMode
        effectDecoder = module.effectDecoder
        self.module = Mutex(module)
    }

    // MARK: - Song timeline

    /// Every row of `subsong` in play order, with start times. See
    /// ``SongTimeline``. Safe from any thread; it takes the lock for the
    /// length of one sequencer pass (milliseconds), so compute it once per
    /// subsong and keep it.
    ///
    /// - Precondition: `subsong` is in `0..<numSubsongs`.
    public func timeline(subsong: Int = 0) -> SongTimeline? {
        module.withLock { $0.timeline(subsong: subsong) }
    }

    // MARK: - Samples

    /// The waveform of a sample, for drawing. `nil` if there is no such
    /// sample or it has no waveform (an empty slot, or an OPL instrument).
    /// Safe from any thread. Copies the whole sample, which can be megabytes,
    /// so keep the result rather than asking every frame.
    ///
    /// - Parameter sample: 1-based, like `VoiceState.sample`. It counts
    ///   samples, not instruments: `sampleNames[sample - 1]` is its name.
    public func sampleData(_ sample: Int) -> SampleData? {
        module.withLock { $0.sampleData(sample) }
    }

    // MARK: - Pattern data

    public func rowsInPattern(_ pattern: Int) -> Int {
        module.withLock { $0.rowsInPattern(pattern) }
    }

    public func rowsPerBeat(in pattern: Int) -> Int {
        module.withLock { $0.rowsPerBeat(in: pattern) }
    }

    public func rowsPerMeasure(in pattern: Int) -> Int {
        module.withLock { $0.rowsPerMeasure(in: pattern) }
    }

    public func patternName(_ pattern: Int) -> String {
        module.withLock { $0.patternName(pattern) }
    }

    /// One cell of a pattern, decoded: what it does rather than how the
    /// tracker writes it. Empty if there is no such cell. Safe from any thread.
    public func cell(pattern: Int, row: Int, channel: Int) -> PatternCell {
        module.withLock { $0.cell(pattern: pattern, row: row, channel: channel, decoder: effectDecoder) }
    }

    /// The cells of one row, one per channel, taking the lock once.
    public func cells(pattern: Int, row: Int) -> [PatternCell] {
        module.withLock { module in
            (0..<numChannels).map {
                module.cell(pattern: pattern, row: row, channel: $0, decoder: effectDecoder)
            }
        }
    }

    public func cellRaw(pattern: Int, row: Int, channel: Int, field: Module.CellField) -> UInt8 {
        module.withLock { $0.cellRaw(pattern: pattern, row: row, channel: channel, field: field) }
    }

    public func cellFormatted(pattern: Int, row: Int, channel: Int, field: Module.CellField) -> String {
        module.withLock { $0.cellFormatted(pattern: pattern, row: row, channel: channel, field: field) }
    }

    public func cellFormatted(pattern: Int, row: Int, channel: Int, width: Int = 0, pad: Bool = true) -> String {
        module.withLock { $0.cellFormatted(pattern: pattern, row: row, channel: channel, width: width, pad: pad) }
    }

    public func cellHighlight(pattern: Int, row: Int, channel: Int, width: Int = 0, pad: Bool = true) -> String {
        module.withLock { $0.cellHighlight(pattern: pattern, row: row, channel: channel, width: width, pad: pad) }
    }

    /// One formatted row across all channels, taking the lock once.
    public func rowFormatted(pattern: Int, row: Int, width: Int = 0, pad: Bool = true) -> [String] {
        module.withLock { m in
            (0..<numChannels).map { m.cellFormatted(pattern: pattern, row: row, channel: $0, width: width, pad: pad) }
        }
    }
}
