/// Carries out a ``Looping`` while rendering: counts the times the song
/// loops, and fades it out after the last repeat.
///
/// libopenmpt does the looping itself. Its repeat count goes down each time,
/// which is how this notices. When the song should fade or never end, the
/// count is set too high to run out.
struct Looper {
    var looping = Looping.once
    /// `nil` if the song has no loop we can measure. It still repeats and
    /// fades, but seeking can't go past the first time through.
    var section: LoopSection?
    /// When the song ends, if it can only play once (see
    /// `SongTimeline.onlyEnd`).
    var onlyEnd: Double?
    /// What to add to libopenmpt's position to get the time since the start
    /// of the song. libopenmpt keeps counting up when a song loops, so this
    /// only makes up for repeats that a seek skipped.
    private(set) var positionOffset = 0.0
    /// The fade's gain right now, 0...1.
    private(set) var gain: Float = 1

    private let sampleRate: Int
    /// Times the song has gone back to its loop point.
    private var loops = 0
    private var armedCount: Int32 = 0
    /// How far through the fade we are, 0...1, or `nil` when not fading.
    private var fadeProgress: Double?
    /// Whether a seek went past the end of a song that only plays once.
    private var isPastEnd = false

    init(section: LoopSection?, onlyEnd: Double? = nil, sampleRate: Int) {
        self.section = section
        self.onlyEnd = onlyEnd
        self.sampleRate = sampleRate
    }

    /// Gives libopenmpt the repeat count that `looping` needs from here. Call
    /// after changing `looping`.
    mutating func arm(_ module: Module) {
        switch looping {
        case _ where onlyEnd != nil:
            armedCount = 0
        case .repeats(let count, let fadeOut) where fadeOut <= 0:
            armedCount = Int32(clamping: max(0, count - loops))
        case .forever, .repeats:
            armedCount = .max
        }
        module.setRepeatCount(armedCount)
        if !shouldFade {
            setFadeProgress(nil)
        }
    }

    /// Call after a seek to the first time through the song.
    mutating func restart(_ module: Module) {
        loops = 0
        positionOffset = 0
        isPastEnd = false
        setFadeProgress(nil)
        arm(module)
    }

    /// Seeks to `seconds` from the start of the song, counting repeats.
    mutating func seek(_ module: Module, toSeconds seconds: Double) {
        guard let section else {
            module.seek(toSeconds: seconds)
            let isPastEnd = onlyEnd.map { module.positionSeconds >= $0 - 1e-6 } ?? false
            if onlyEnd != nil, !isPastEnd {
                // After seeking to a time, libopenmpt no longer knows which
                // rows belong to earlier subsongs, and would play on into
                // them. Seeking to a row works that out again.
                module.seek(order: module.currentOrder, row: module.currentRow)
            }
            restart(module)
            self.isPastEnd = isPastEnd
            return
        }
        loops = section.loops(atSeconds: seconds)
        if case .repeats(let count, let fadeOut) = looping, fadeOut <= 0 {
            // Nothing plays after the last repeat, so stay in it.
            loops = min(loops, max(0, count))
        }
        positionOffset = Double(loops) * section.length
        module.seek(toSeconds: seconds - positionOffset)
        setFadeProgress(nil)
        arm(module)
        if shouldFade, case .repeats(let count, _) = looping {
            let fadeStart = section.end + Double(max(0, count)) * section.length
            setFadeProgress((seconds - fadeStart) / fadeSeconds)
        }
    }

    /// Goes back to a row that was rendered before, in whichever time through
    /// the song that was.
    mutating func seek(_ module: Module, to row: RowStart) {
        if section == nil {
            restart(module)
        } else {
            seek(module, toSeconds: row.positionSeconds)
            // libopenmpt goes to the next row after a time, so aim just
            // before. Going by time tells apart the rows of a pattern loop.
            module.seek(toSeconds: row.positionSeconds - positionOffset - 0.001)
            if module.currentOrder == row.order, module.currentRow == row.row {
                return
            }
        }
        module.seek(order: row.order, row: row.row)
    }

    /// Call after rendering the first frame of a tick, which is when
    /// libopenmpt goes back to the loop point.
    mutating func countLoops(_ module: Module) {
        let count = module.repeatCount
        guard count < armedCount else {
            return
        }
        loops += Int(armedCount - count)
        armedCount = count
        if shouldFade, fadeProgress == nil {
            setFadeProgress(0)
        }
    }

    // MARK: - Fading

    /// Whether the song is over before libopenmpt says so.
    var isFinished: Bool { isPastEnd || fadeProgress.map { $0 >= 1 } ?? false }

    /// The most frames to render before checking `isFinished`.
    var framesUntilSilent: Int {
        guard let fadeProgress else {
            return .max
        }
        return max(1, Int(((1 - fadeProgress) * fadeFrames).rounded(.up)))
    }

    /// Applies the fade to frames that were just rendered.
    mutating func fade(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        guard var progress = fadeProgress else {
            return
        }
        let step = 1 / fadeFrames
        for i in 0..<frames {
            let gain = Self.gain(at: progress)
            left[i] *= gain
            right[i] *= gain
            progress += step
        }
        // Rounding must not leave a frame over at the end.
        setFadeProgress(progress > 1 - step / 2 ? 1 : progress)
    }
}

// MARK: - Private

private extension Looper {
    var fadeSeconds: Double {
        if case .repeats(_, let fadeOut) = looping {
            max(0, fadeOut)
        } else {
            0
        }
    }

    var fadeFrames: Double { max(1, fadeSeconds * Double(sampleRate)) }

    /// Whether the song has played all its repeats and has a fade to do.
    var shouldFade: Bool {
        if case .repeats(let count, let fadeOut) = looping {
            fadeOut > 0 && loops > max(0, count)
        } else {
            false
        }
    }

    mutating func setFadeProgress(_ progress: Double?) {
        fadeProgress = progress.map { min(max($0, 0), 1) }
        gain = fadeProgress.map(Self.gain) ?? 1
    }

    /// Squared, because loudness isn't linear in amplitude.
    static func gain(at progress: Double) -> Float {
        let level = Float(max(0, 1 - progress))
        return level * level
    }
}
