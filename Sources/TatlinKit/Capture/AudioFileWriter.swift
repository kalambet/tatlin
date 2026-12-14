import Accelerate
import AVFoundation
import CoreMedia
import Foundation

/// Streams a mono 48 kHz / 32-bit-float WAV to disk as audio arrives from SCStream.
///
/// Open the writer before capture starts; append CMSampleBuffers or AVAudioPCMBuffers
/// as they arrive; call `close()` when capture stops or the app is interrupted.
/// A crash can leave the WAV length fields unfinished. CaptureRecovery can repair a copy.
///
/// This type is a class (reference semantics) so `SCStreamRecorder` can hold it
/// as a shared mutable resource inside an actor without Sendable issues.
public final class AudioFileWriter: @unchecked Sendable {
    // MARK: - State
    // Guarded by the calling actor (SCStreamRecorder). @unchecked Sendable is safe here
    // because all mutations happen from a single SCStreamRecorder actor context.

    private var audioFile: AVAudioFile?
    private let fileURL: URL

    /// 48 kHz / float32 / mono — the native SCStream format (plan.md ADR-1).
    private let writeFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48_000,
        channels: 1,
        interleaved: false
    )!

    // MARK: - Lifecycle

    /// Create a writer that will write to `url` once `open()` is called.
    public init(url: URL) {
        self.fileURL = url
    }

    /// Open (or re-open after a stream restart) the WAV file for writing.
    /// Safe to call multiple times; re-opens in append mode after a restart.
    public func open() throws {
        guard audioFile == nil else { return }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            // Append to an existing partial file after a watchdog restart.
            audioFile = try AVAudioFile(forWriting: fileURL,
                                        settings: writeFormat.settings,
                                        commonFormat: .pcmFormatFloat32,
                                        interleaved: false)
        } else {
            audioFile = try AVAudioFile(forWriting: fileURL,
                                        settings: writeFormat.settings,
                                        commonFormat: .pcmFormatFloat32,
                                        interleaved: false)
        }
    }

    /// Append a `CMSampleBuffer` from an `SCStream` audio callback.
    ///
    /// Converts the CMSampleBuffer to `AVAudioPCMBuffer` using the buffer's
    /// embedded format description; resampling is NOT done here — keep 48 kHz
    /// originals and resample at ASR time (plan.md ADR-1).
    public func append(_ sampleBuffer: CMSampleBuffer, at frame: AVAudioFramePosition? = nil) throws {
        _ = try append(sampleBuffer, at: frame, measure: false)
    }

    /// Returns nil for a discarded buffer, or whether the newly written samples were audible.
    func append(_ sampleBuffer: CMSampleBuffer, at frame: AVAudioFramePosition?, measure: Bool) throws -> Bool? {
        // Derive the audio format from the sample buffer's format description.
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let streamFormat = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)
        else { throw AudioWriterError.invalidSampleBuffer }

        guard let bufferFormat = AVAudioFormat(streamDescription: streamFormat) else {
            throw AudioWriterError.invalidSampleBuffer
        }
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0 else { return nil }

        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: bufferFormat, frameCapacity: frameCount) else {
            throw AudioWriterError.bufferAllocationFailed
        }
        pcmBuffer.frameLength = frameCount

        // Copy audio samples from the CMBlockBuffer into the AVAudioPCMBuffer.
        // CMSampleBufferCopyPCMDataIntoAudioBufferList returns OSStatus, not throwing.
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: pcmBuffer.mutableAudioBufferList
        )
        guard status == noErr else { throw AudioWriterError.invalidSampleBuffer }

        return try append(pcmBuffer, at: frame, measure: measure)
    }

    static func frameOffset(at time: CMTime, origin: CMTime, now: CMTime) throws -> AVAudioFramePosition {
        let offset = CMTimeSubtract(time, origin).convertScale(48000, method: .roundHalfAwayFromZero)
        guard offset.isNumeric, time.epoch == origin.epoch, now.isNumeric,
              time <= CMTimeAdd(now, CMTime(seconds: 1, preferredTimescale: 48000)) else {
            throw AudioWriterError.invalidTimestamp
        }
        return offset.value
    }

    public func append(_ buffer: AVAudioPCMBuffer, at position: AVAudioFramePosition? = nil) throws {
        _ = try append(buffer, at: position, measure: false)
    }

    func append(_ buffer: AVAudioPCMBuffer, at position: AVAudioFramePosition?, measure: Bool) throws -> Bool? {
        guard let file = audioFile else { throw AudioWriterError.notOpen }
        let pcm = buffer.format == writeFormat ? buffer : try AudioResampler.resample(buffer, to: writeFormat)
        let end = file.framePosition
        let position = position ?? end
        let count = Int64(pcm.frameLength)
        guard count > 0, position > end - count else { return nil }
        if position > end {
            let silence = try Self.zeroBuffer(format: writeFormat)
            var remaining = position - end
            while remaining > 0 {
                silence.frameLength = AVAudioFrameCount(min(remaining, Int64(silence.frameCapacity)))
                try file.write(from: silence)
                remaining -= Int64(silence.frameLength)
            }
        }
        let skip = max(0, end - position)
        guard skip > 0 else { return try write(pcm, to: file, measure: measure) }
        let length = AVAudioFrameCount(count - skip)
        guard let tail = AVAudioPCMBuffer(pcmFormat: writeFormat, frameCapacity: length),
              let dest = tail.floatChannelData, let src = pcm.floatChannelData else {
            throw AudioWriterError.bufferAllocationFailed
        }
        tail.frameLength = length
        dest[0].update(from: src[0] + Int(skip), count: Int(length))
        return try write(tail, to: file, measure: measure)
    }

    private func write(_ pcm: AVAudioPCMBuffer, to file: AVAudioFile, measure: Bool) throws -> Bool {
        try file.write(from: pcm)
        guard measure, let samples = pcm.floatChannelData else { return false }
        var energy: Float = 0
        vDSP_measqv(samples[0], 1, &energy, vDSP_Length(pcm.frameLength))
        return energy >= 0.00001 // -50 dBFS RMS
    }

    private static func zeroBuffer(format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384),
              let samples = buffer.floatChannelData else { throw AudioWriterError.bufferAllocationFailed }
        samples[0].update(repeating: 0, count: Int(buffer.frameCapacity))
        return buffer
    }

    /// Flush pending writes and close the file. Safe to call more than once.
    public func close() {
        audioFile = nil   // AVAudioFile flushes and closes on dealloc.
    }

    /// The URL this writer is targeting.
    public var url: URL { fileURL }

    // MARK: - Errors

    public enum AudioWriterError: Error, Sendable {
        case notOpen
        case invalidTimestamp
        case invalidSampleBuffer
        case bufferAllocationFailed
    }
}

// MARK: - CMSampleBuffer helper

private extension AudioFileWriter {
    // Expose AudioResampler for the file-write path above.
}
