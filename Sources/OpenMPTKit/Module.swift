import Clibopenmpt
import Foundation

public enum OpenMPTError: Error, LocalizedError {
    case loadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .loadFailed(let msg): return "Failed to load module: \(msg)"
        }
    }
}

/// A loaded tracker module. Wraps an `openmpt_module *` and owns its lifetime.
///
/// `Module` is the low-level, single-owner binding. libopenmpt objects are
/// not thread-safe, so `Module` is deliberately **not** `Sendable`: the
/// compiler keeps each instance confined to one isolation domain. To hand a
/// module to another thread, transfer it (e.g. into a `Renderer`, which
/// takes it as `sending`).
///
/// Most apps should use `Player` (real-time playback) and `ModuleInfo`
/// (thread-safe metadata and pattern data) instead.
public final class Module {
    let handle: OpaquePointer

    public convenience init(url: URL) throws {
        try self.init(data: try Data(contentsOf: url))
    }

    public init(data: Data) throws {
        var errorCode: Int32 = OPENMPT_ERROR_OK
        var errorMessage: UnsafePointer<CChar>? = nil

        let ptr = data.withUnsafeBytes { buf -> OpaquePointer? in
            openmpt_module_create_from_memory2(
                buf.baseAddress, buf.count,
                nil, nil,           // log: silent
                nil, nil,           // error func: default
                &errorCode, &errorMessage,
                nil                 // no initial ctls
            )
        }

        if let msg = errorMessage {
            let description = String(cString: msg)
            openmpt_free_string(msg)
            if let ptr { openmpt_module_destroy(ptr) }
            throw OpenMPTError.loadFailed(description)
        }
        guard let ptr else {
            throw OpenMPTError.loadFailed("unknown error (code \(errorCode))")
        }
        handle = ptr
    }

    deinit {
        openmpt_module_destroy(handle)
    }

    // MARK: - Supported formats

    /// The file extensions this libopenmpt build can load, lower-case and
    /// without a leading dot (e.g. `"mod"`, `"s3m"`, `"xm"`, `"it"`).
    ///
    /// Use it to build file-picker filters such as `NSOpenPanel`'s
    /// allowed content types. libopenmpt detects formats by content, not by
    /// extension, so this is a hint for UI, not a guarantee that a file loads.
    public static let supportedExtensions: [String] = {
        guard let raw = openmpt_get_supported_extensions() else { return [] }
        defer { openmpt_free_string(raw) }
        return String(cString: raw)
            .split(separator: ";", omittingEmptySubsequences: true)
            .map(String.init)
    }()

    /// Whether libopenmpt supports files with the given extension.
    ///
    /// - Parameter fileExtension: An extension without a leading dot, such as
    ///   `URL.pathExtension`. Case is ignored.
    public static func isExtensionSupported(_ fileExtension: String) -> Bool {
        openmpt_is_extension_supported(fileExtension) != 0
    }

    // MARK: - Metadata

    private func metadata(_ key: String) -> String {
        guard let raw = openmpt_module_get_metadata(handle, key) else { return "" }
        defer { openmpt_free_string(raw) }
        return String(cString: raw)
    }

    public var title: String { metadata("title") }
    public var artist: String { metadata("artist") }
    public var type: String { metadata("type") }
    public var typeLong: String { metadata("type_long") }
    public var tracker: String { metadata("tracker") }
    public var date: String { metadata("date") }
    public var message: String { metadata("message") }

    // MARK: - Counts

    public var numChannels: Int { Int(openmpt_module_get_num_channels(handle)) }
    public var numOrders: Int { Int(openmpt_module_get_num_orders(handle)) }
    public var numPatterns: Int { Int(openmpt_module_get_num_patterns(handle)) }
    public var numInstruments: Int { Int(openmpt_module_get_num_instruments(handle)) }
    public var numSamples: Int { Int(openmpt_module_get_num_samples(handle)) }
    public var numSubsongs: Int { Int(openmpt_module_get_num_subsongs(handle)) }

    // MARK: - Named lists

    public var sampleNames: [String] {
        (0..<numSamples).map { i in
            guard let raw = openmpt_module_get_sample_name(handle, Int32(i)) else { return "" }
            defer { openmpt_free_string(raw) }
            return String(cString: raw)
        }
    }

    public var instrumentNames: [String] {
        (0..<numInstruments).map { i in
            guard let raw = openmpt_module_get_instrument_name(handle, Int32(i)) else { return "" }
            defer { openmpt_free_string(raw) }
            return String(cString: raw)
        }
    }

    public var subsongNames: [String] {
        (0..<numSubsongs).map { i in
            guard let raw = openmpt_module_get_subsong_name(handle, Int32(i)) else { return "" }
            defer { openmpt_free_string(raw) }
            return String(cString: raw)
        }
    }

    public func patternForOrder(_ order: Int) -> Int {
        Int(openmpt_module_get_order_pattern(handle, Int32(order)))
    }

    public func rowsInPattern(_ pattern: Int) -> Int {
        Int(openmpt_module_get_pattern_num_rows(handle, Int32(pattern)))
    }

    public func rowsPerBeat(in pattern: Int) -> Int {
        Int(openmpt_module_get_pattern_rows_per_beat(handle, Int32(pattern)))
    }

    public func rowsPerMeasure(in pattern: Int) -> Int {
        Int(openmpt_module_get_pattern_rows_per_measure(handle, Int32(pattern)))
    }

    public func patternName(_ pattern: Int) -> String {
        guard let raw = openmpt_module_get_pattern_name(handle, Int32(pattern)) else { return "" }
        defer { openmpt_free_string(raw) }
        return String(cString: raw)
    }

    // MARK: - Pattern cell data

    /// One field of a pattern cell. Values mirror libopenmpt's
    /// `OPENMPT_MODULE_COMMAND_*` constants.
    public enum CellField: Int32, Sendable {
        case note         = 0
        case instrument   = 1
        case volumeEffect = 2
        case effect       = 3
        case volume       = 4
        case parameter    = 5
    }

    /// Raw byte value of one field of one cell. Interpretation depends on
    /// the field — e.g. for `.note` the value is a libopenmpt note code
    /// (1..120, with special values for note-off / cut / fade).
    public func cellRaw(pattern: Int, row: Int, channel: Int, field: CellField) -> UInt8 {
        openmpt_module_get_pattern_row_channel_command(
            handle, Int32(pattern), Int32(row), Int32(channel), Int32(field.rawValue))
    }

    /// Pre-formatted display string for one field of one cell (e.g. "C-4",
    /// "A0", "v64"). Empty if the field is unset.
    public func cellFormatted(pattern: Int, row: Int, channel: Int, field: CellField) -> String {
        guard let raw = openmpt_module_format_pattern_row_channel_command(
            handle, Int32(pattern), Int32(row), Int32(channel), Int32(field.rawValue))
        else { return "" }
        defer { openmpt_free_string(raw) }
        return String(cString: raw)
    }

    /// Pre-formatted display string for an entire cell (all fields), padded
    /// or truncated to `width` characters. Pass `width = 0` to get the
    /// format's natural width.
    public func cellFormatted(pattern: Int, row: Int, channel: Int, width: Int = 0, pad: Bool = true) -> String {
        guard let raw = openmpt_module_format_pattern_row_channel(
            handle, Int32(pattern), Int32(row), Int32(channel), width, pad ? 1 : 0)
        else { return "" }
        defer { openmpt_free_string(raw) }
        return String(cString: raw)
    }

    /// Highlighting hint string aligned to `cellFormatted(...)`. Each
    /// character indicates how the corresponding character of the formatted
    /// cell should be coloured. See libopenmpt docs for the legend.
    public func cellHighlight(pattern: Int, row: Int, channel: Int, width: Int = 0, pad: Bool = true) -> String {
        guard let raw = openmpt_module_highlight_pattern_row_channel(
            handle, Int32(pattern), Int32(row), Int32(channel), width, pad ? 1 : 0)
        else { return "" }
        defer { openmpt_free_string(raw) }
        return String(cString: raw)
    }

    // MARK: - Current playback state
    //
    // These read libopenmpt's internal state directly. A UI should not poll
    // the rendering module; use `Player.state` instead, which publishes
    // snapshots from the render thread.

    public var currentOrder: Int { Int(openmpt_module_get_current_order(handle)) }
    public var currentPattern: Int { Int(openmpt_module_get_current_pattern(handle)) }
    public var currentRow: Int { Int(openmpt_module_get_current_row(handle)) }
    public var currentSpeed: Int { Int(openmpt_module_get_current_speed(handle)) }
    public var currentTempo: Double { openmpt_module_get_current_tempo2(handle) }
    public var currentPlayingChannels: Int { Int(openmpt_module_get_current_playing_channels(handle)) }
    public var estimatedBPM: Double { openmpt_module_get_current_estimated_bpm(handle) }

    public func channelVUMono(_ channel: Int) -> Float { openmpt_module_get_current_channel_vu_mono(handle, Int32(channel)) }
    public func channelVULeft(_ channel: Int) -> Float { openmpt_module_get_current_channel_vu_left(handle, Int32(channel)) }
    public func channelVURight(_ channel: Int) -> Float { openmpt_module_get_current_channel_vu_right(handle, Int32(channel)) }

    // MARK: - Voice state (OpenMPTKit patch)

    /// Where rendering is within the current tick. libopenmpt never mixes
    /// across a tick boundary in one chunk, so rendering exactly
    /// `framesUntilTickEnd` frames stops on a boundary without changing the
    /// audio.
    public struct TickState: Sendable, Hashable {
        /// Frames left in the current tick; 0 means the next render starts
        /// a new tick.
        public var framesUntilTickEnd: Int
        public var framesPerTick: Int
        /// Tick within the current row, 0-based.
        public var tick: Int
        /// Ticks on the current row, including pattern delays.
        public var ticksPerRow: Int
        /// Rendering the fade-out after the song ended, not a real tick.
        public var isFading: Bool
    }

    public var tickState: TickState {
        var raw = openmpt_tick_state()
        _ = openmpt_module_get_tick_state(handle, &raw)
        return TickState(
            framesUntilTickEnd: Int(raw.frames_until_tick_end),
            framesPerTick: Int(raw.frames_per_tick),
            tick: Int(raw.tick),
            ticksPerRow: Int(raw.ticks_per_row),
            isFading: raw.fading != 0
        )
    }

    /// Maximum number of mixer voices (pattern channels plus background).
    public var maxVoices: Int { Int(openmpt_module_get_max_voices(handle)) }

    /// How to interpret `VoiceState.period` for this module.
    public var pitchMode: PitchMode {
        PitchMode(rawValue: Int(openmpt_module_get_pitch_mode(handle))) ?? .amigaPeriods
    }

    /// Copy the voice state at the end of the last render into `buffer`
    /// without allocating. Returns the number of entries written.
    public func voiceStates(into buffer: UnsafeMutableBufferPointer<openmpt_voice_state>) -> Int {
        guard let base = buffer.baseAddress, !buffer.isEmpty else { return 0 }
        return Int(openmpt_module_get_voice_states(handle, base, Int32(clamping: buffer.count)))
    }

    /// Voice state at the end of the last render.
    public var voices: [VoiceState] {
        var raw = [openmpt_voice_state](repeating: openmpt_voice_state(), count: numChannels + 64)
        let n = raw.withUnsafeMutableBufferPointer { voiceStates(into: $0) }
        return raw.prefix(n).map(VoiceState.init)
    }

    // MARK: - Song timeline

    /// Every row of `subsong` in play order, with start times. See
    /// ``SongTimeline``.
    ///
    /// Runs libopenmpt's sequencer over the whole subsong without rendering:
    /// a few milliseconds for a typical module. Doesn't change the playback
    /// position. Returns `nil` only if libopenmpt fails (out of memory).
    ///
    /// - Precondition: `subsong` is in `0..<numSubsongs`.
    public func timeline(subsong: Int = 0) -> SongTimeline? {
        precondition((0..<numSubsongs).contains(subsong), "subsong \(subsong) out of range 0..<\(numSubsongs)")
        var raw = openmpt_timeline()
        guard openmpt_module_get_timeline(handle, Int32(subsong), &raw) != 0 else {
            return nil
        }
        defer { openmpt_timeline_free(&raw) }

        let played = UnsafeBufferPointer(start: raw.rows, count: Int(raw.count))
        let rows = played.map {
            SongTimeline.Row(
                order: Int($0.order),
                pattern: patternForOrder(Int($0.order)),
                row: Int($0.row),
                startSeconds: $0.seconds
            )
        }
        let restart = (order: Int(raw.restart_order), row: Int(raw.restart_row))
        let loopStartIndex = rows.firstIndex { $0.order == restart.order && $0.row == restart.row }
        return SongTimeline(
            rows: rows,
            loopStartIndex: loopStartIndex,
            durationSeconds: raw.duration,
            isWrittenToLoop: loopStartIndex.map { $0 > 0 || jumpsBack(from: rows[rows.count - 1], to: rows[$0]) } ?? false
        )
    }

    /// Whether `last` has a position jump that leads to `target`. A jump past
    /// the end of the order list also starts the song over, but composers use
    /// it to end a song, so it doesn't count.
    private func jumpsBack(from last: SongTimeline.Row, to target: SongTimeline.Row) -> Bool {
        let positionJump = 12  // CMD_POSITIONJUMP in soundlib/modcommand.h, the same for every format
        return (0..<numChannels).contains { channel in
            func raw(_ field: CellField) -> Int {
                Int(cellRaw(pattern: last.pattern, row: last.row, channel: channel, field: field))
            }
            // A jump can land on a skipped order just before the target.
            return raw(.effect) == positionJump && raw(.parameter) <= target.order
        }
    }

    // MARK: - Playback

    /// Total duration of the (currently selected sub-)song in seconds.
    public var durationSeconds: Double {
        openmpt_module_get_duration_seconds(handle)
    }

    /// Current playback position in seconds.
    public var positionSeconds: Double {
        openmpt_module_get_position_seconds(handle)
    }

    /// Seek to the given position. Returns the actual position reached.
    @discardableResult
    public func seek(toSeconds seconds: Double) -> Double {
        openmpt_module_set_position_seconds(handle, seconds)
    }

    /// How many times the song should repeat after the first playthrough.
    /// `0` = play once (default), `-1` = loop forever.
    public func setRepeatCount(_ count: Int32) {
        _ = openmpt_module_set_repeat_count(handle, count)
    }

    /// Repeats left. Goes down by one each time the song loops, unless it
    /// repeats forever.
    var repeatCount: Int32 { openmpt_module_get_repeat_count(handle) }

    /// Seek to the start of `row` in the pattern at `order`. Returns the
    /// resulting position in seconds.
    @discardableResult
    public func seek(order: Int, row: Int) -> Double {
        openmpt_module_set_position_order_row(handle, Int32(order), Int32(row))
    }

    /// Select a subsong. `-1` plays all subsongs consecutively.
    public func selectSubsong(_ subsong: Int) {
        _ = openmpt_module_select_subsong(handle, Int32(subsong))
    }

    public var selectedSubsong: Int { Int(openmpt_module_get_selected_subsong(handle)) }

    /// Mixer settings that can be changed at any time.
    public enum RenderParameter: Sendable, Hashable {
        /// Master gain in millibels (default 0).
        case masterGain(millibel: Int32)
        /// Stereo separation in percent, 0...200 (default 100).
        case stereoSeparation(percent: Int32)
        /// Interpolation filter taps: 0 = default, 1 = none, 2 = linear,
        /// 4 = cubic, 8 = windowed sinc.
        case interpolationFilterLength(Int32)
        /// Volume ramping strength: -1 = default, 0 = off, up to 10.
        case volumeRamping(Int32)
    }

    public func setRenderParameter(_ parameter: RenderParameter) {
        let (param, value): (Int32, Int32) = switch parameter {
        case .masterGain(let v): (OPENMPT_MODULE_RENDER_MASTERGAIN_MILLIBEL, v)
        case .stereoSeparation(let v): (OPENMPT_MODULE_RENDER_STEREOSEPARATION_PERCENT, v)
        case .interpolationFilterLength(let v): (OPENMPT_MODULE_RENDER_INTERPOLATIONFILTER_LENGTH, v)
        case .volumeRamping(let v): (OPENMPT_MODULE_RENDER_VOLUMERAMPING_STRENGTH, v)
        }
        _ = openmpt_module_set_render_param(handle, param, value)
    }

    /// Playback controls exposed through libopenmpt's `ctl` interface. Keys
    /// are static strings so applying them never allocates, which keeps
    /// them safe to use from a real-time thread.
    public enum Control: Sendable, Hashable {
        /// Emulate the Amiga's Paula resampler for Amiga modules
        /// (`render.resampler.emulate_amiga`).
        case emulateAmiga(Bool)
        /// Tempo multiplier, e.g. 1.0 = normal (`play.tempo_factor`).
        case tempoFactor(Double)
        /// Pitch multiplier, e.g. 1.0 = normal (`play.pitch_factor`).
        case pitchFactor(Double)
    }

    public func setControl(_ control: Control) {
        switch control {
        case .emulateAmiga(let on):
            Self.withKey("render.resampler.emulate_amiga") {
                _ = openmpt_module_ctl_set_boolean(handle, $0, on ? 1 : 0)
            }
        case .tempoFactor(let f):
            Self.withKey("play.tempo_factor") {
                _ = openmpt_module_ctl_set_floatingpoint(handle, $0, f)
            }
        case .pitchFactor(let f):
            Self.withKey("play.pitch_factor") {
                _ = openmpt_module_ctl_set_floatingpoint(handle, $0, f)
            }
        }
    }

    private static func withKey(_ key: StaticString, _ body: (UnsafePointer<CChar>) -> Void) {
        key.withUTF8Buffer { buf in
            buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count + 1) { body($0) }
        }
    }

    /// Silence a pattern channel and its background voices, or let them sound
    /// again. The channel keeps playing unheard, effects included, so the
    /// song itself doesn't change: tempo changes and jumps on a muted channel
    /// still happen. Channels that the file mutes stay silent either way.
    ///
    /// Survives seeking. Doesn't allocate.
    ///
    /// - Precondition: `channel` is in `0..<numChannels`.
    public func setMuted(_ isMuted: Bool, channel: Int) {
        precondition((0..<numChannels).contains(channel), "channel \(channel) out of range 0..<\(numChannels)")
        _ = openmpt_module_set_channel_mute(handle, Int32(channel), isMuted ? 1 : 0)
    }

    /// Render `frameCount` stereo frames of float audio into the supplied
    /// (already-allocated) left/right buffers. Returns the number of frames
    /// actually rendered — `0` means end of song.
    public func renderStereo(
        sampleRate: Int32,
        frameCount: Int,
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>
    ) -> Int {
        openmpt_module_read_float_stereo(handle, sampleRate, frameCount, left, right)
    }
}
