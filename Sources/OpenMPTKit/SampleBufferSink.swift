#if canImport(AVFoundation)
import AVFoundation

/// Queues audio with the system's buffered player, which AirPlay can stream
/// ahead of time, so pausing and seeking don't have to wait for the speaker.
final class SampleBufferSink: AudioSink {
    private let sampleRate: Int
    private let interrupter: Interrupter
    private let format: CMAudioFormatDescription
    private var synchronizer: AVSampleBufferRenderSynchronizer
    private var renderer: AVSampleBufferAudioRenderer
    private var receiver: AVSampleBufferAudioRenderer.Receiver

    init(sampleRate: Int, interrupter: Interrupter) {
        self.sampleRate = sampleRate
        self.interrupter = interrupter
        format = Self.format(sampleRate: sampleRate)
        synchronizer = AVSampleBufferRenderSynchronizer()
        renderer = AVSampleBufferAudioRenderer()
        receiver = synchronizer.sampleBufferReceiver(adding: renderer)
    }

    var volume: Float {
        get { renderer.volume }
        set {
            if renderer.volume != newValue {
                renderer.volume = newValue
            }
        }
    }

    var clock: any PlaybackClock { SynchronizerClock(synchronizer: synchronizer, sampleRate: sampleRate) }

    func play() { synchronizer.rate = 1 }

    func pause() { synchronizer.rate = 0 }

    func enqueue(_ audio: StereoAudio, at frame: Int64) async -> EnqueueResult {
        let buffer = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(
            Self.sampleBuffer(audio, format: format, at: time(frame))
        )
        let box = ReceiverBox(receiver: receiver)
        return await interrupter.run {
            do {
                switch try await box.receiver.enqueue(buffer) {
                case .enqueued:
                    return .queued
                case .enqueuedWithSuggestedFlush, .cancelledDueToFlush:
                    return .lost
                case .cancelledDueToError:
                    return .failed
                @unknown default:
                    return .failed
                }
            } catch is CancellationError {
                return .interrupted
            } catch {
                return .failed
            }
        }
    }

    func wait(for duration: Duration) async -> Bool { await interrupter.wait(for: duration) }

    func flush() { receiver.flush() }

    func flush(from frame: Int64) async -> Bool {
        await receiver.flush(fromSourceTime: time(frame))
    }

    func reset() {
        let now = synchronizer.currentTime()
        let volume = renderer.volume
        synchronizer = AVSampleBufferRenderSynchronizer()
        renderer = AVSampleBufferAudioRenderer()
        renderer.volume = volume
        receiver = synchronizer.sampleBufferReceiver(adding: renderer)
        synchronizer.setRate(0, time: now)
    }
}

// MARK: - Making sample buffers

extension SampleBufferSink {
    /// Interleaved stereo floats.
    static func format(sampleRate: Int) -> CMAudioFormatDescription {
        let bytesPerFrame = UInt32(2 * MemoryLayout<Float>.size)
        let description = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        do {
            return try CMAudioFormatDescription(audioStreamBasicDescription: description)
        } catch {
            preconditionFailure("Stereo float is always a valid format: \(error)")
        }
    }

    static func sampleBuffer(
        _ audio: StereoAudio, format: CMAudioFormatDescription, at time: CMTime
    ) -> CMReadySampleBuffer<CMReadOnlyDataBlockBuffer> {
        var samples: [Float] = []
        samples.reserveCapacity(2 * audio.left.count)
        for (left, right) in zip(audio.left, audio.right) {
            samples.append(left)
            samples.append(right)
        }
        let data = samples.withUnsafeBytes { Data($0) }
        return CMReadySampleBuffer(
            audioDataBuffer: CMReadOnlyDataBlockBuffer(data),
            formatDescription: format,
            sampleCount: audio.left.count,
            presentationTimeStamp: time
        )
    }
}

// MARK: - Private

private extension SampleBufferSink {
    func time(_ frame: Int64) -> CMTime { CMTime(value: frame, timescale: CMTimeScale(sampleRate)) }
}

/// Lets a wait for the receiver be cancelled on its own. Only `enqueue` makes
/// one, and it waits until that task is done before anyone uses the receiver
/// again, so it is never accessed concurrently.
private struct ReceiverBox: @unchecked Sendable {
    let receiver: AVSampleBufferAudioRenderer.Receiver
}

/// The system's own idea of what is being heard, wherever it's playing.
private struct SynchronizerClock: PlaybackClock {
    let synchronizer: AVSampleBufferRenderSynchronizer
    let sampleRate: Int

    var frame: Int64 {
        let time = synchronizer.currentTime()
        guard time.isNumeric else {
            return 0
        }
        return max(0, time.convertScale(CMTimeScale(sampleRate), method: .default).value)
    }
}
#endif
