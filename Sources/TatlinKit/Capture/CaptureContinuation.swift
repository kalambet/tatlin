import AVFoundation
import Foundation

/// Assemble stopped capture attempts for the existing two-track pipeline. The caller
/// holds the session lease, and session.json remains the source of truth on retry.
extension SessionStore {
    func joinCaptureParts(for id: String) throws {
        var session = try load(id: id)
        guard let parts = session.captureParts, let first = parts.first else { return }
        guard session.completedStages.contains(.capture), session.captureStatus != .recording else {
            throw CaptureError.sessionInUse
        }

        let tracks = [(system: session.systemAudioFile, mic: session.micAudioFile)]
            + parts.map { (system: $0.system, mic: $0.mic) }
        let pieces = try tracks.map { part in
            let system = try captureAudioFile(named: part.system, for: id)
            let mic = try captureAudioFile(named: part.mic, for: id)
            return (system: system, mic: mic, frames: max(system?.length ?? 0, mic?.length ?? 0))
        }
        guard pieces.allSatisfy({ $0.frames > 0 }) else {
            throw CaptureContinuationError.incompleteJoin
        }
        let frames = pieces.reduce(0) { $0 + $1.frames }
        // A 32-bit float WAV uses four bytes per frame and RIFF has a 32-bit size field.
        guard frames <= (Int64(UInt32.max) - 1024) / 4 else {
            throw CaptureContinuationError.recordingTooLong
        }

        // Keep the staging paths stable if a further attempt is recorded before a join retry.
        let systemName = "joined-\(first.id)-system.wav"
        let micName = "joined-\(first.id)-mic.wav"
        let systemURL = artifactURL(for: id, named: systemName)
        let micURL = artifactURL(for: id, named: micName)
        // A crash before publishing session.json can leave an unfinished output. Check
        // both paths before opening either so an occupied path cannot affect the inputs.
        let files = FileManager.default
        for url in [systemURL, micURL] {
            guard (try? files.destinationOfSymbolicLink(atPath: url.path)) == nil else {
                throw CaptureContinuationError.incompleteJoin
            }
            guard files.fileExists(atPath: url.path) else { continue }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw CaptureContinuationError.incompleteJoin
            }
        }
        let system = AudioFileWriter(url: systemURL)
        let mic = AudioFileWriter(url: micURL)
        var committed = false
        defer {
            system.close()
            mic.close()
            if !committed {
                try? FileManager.default.removeItem(at: systemURL)
                try? FileManager.default.removeItem(at: micURL)
            }
        }
        try system.open()
        try mic.open()

        var boundary: AVAudioFramePosition = 0
        for piece in pieces {
            try copy(piece.system, to: system, at: boundary)
            try copy(piece.mic, to: mic, at: boundary)
            boundary += piece.frames
        }
        // Keep a wholly absent track silent for the full session. A one-frame zero at
        // the end asks the writer to pad its timeline, and drops if already covered.
        let end = try silenceFrame()
        if boundary > 0 {
            try system.append(end, at: boundary - 1)
            try mic.append(end, at: boundary - 1)
        }
        system.close()
        mic.close()

        let savedSystem = try AVAudioFile(forReading: systemURL)
        let savedMic = try AVAudioFile(forReading: micURL)
        guard savedSystem.length == frames, savedMic.length == frames else {
            throw CaptureContinuationError.incompleteJoin
        }

        let originalNames = [session.systemAudioFile, session.micAudioFile] + parts.flatMap { [$0.system, $0.mic] }
        session.retainedCaptureFiles = (session.retainedCaptureFiles ?? []) + originalNames
        session.systemAudioFile = systemName
        session.micAudioFile = micName
        session.captureParts = nil
        try write(session)
        committed = true
    }

    private func captureAudioFile(named name: String, for id: String) throws -> AVAudioFile? {
        let url = artifactURL(for: id, named: name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { return nil }
        guard file.processingFormat.sampleRate == 48_000, file.processingFormat.channelCount == 1 else {
            throw CaptureContinuationError.unsupportedTrack
        }
        return file
    }

    private func copy(_ source: AVAudioFile?, to writer: AudioFileWriter, at offset: AVAudioFramePosition) throws {
        guard let source else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 32_768) else {
            throw AudioFileWriter.AudioWriterError.bufferAllocationFailed
        }
        while source.framePosition < source.length {
            let position = offset + source.framePosition
            try source.read(into: buffer)
            guard buffer.frameLength > 0 else { throw CaptureContinuationError.incompleteJoin }
            try writer.append(buffer, at: position)
        }
    }

    private func silenceFrame() throws -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1),
              let samples = buffer.floatChannelData else { throw AudioFileWriter.AudioWriterError.bufferAllocationFailed }
        buffer.frameLength = 1
        samples[0][0] = 0
        return buffer
    }
}

private enum CaptureContinuationError: LocalizedError {
    case recordingTooLong, unsupportedTrack, incompleteJoin

    var errorDescription: String? {
        switch self {
        case .recordingTooLong: "The recording exceeds the WAV size limit. All audio parts are still saved."
        case .unsupportedTrack: "Tatlin could not join a saved audio format. All audio parts are still saved."
        case .incompleteJoin: "Tatlin could not join both audio tracks. All audio parts are still saved."
        }
    }
}
