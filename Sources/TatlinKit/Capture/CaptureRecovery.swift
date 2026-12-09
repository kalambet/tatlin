import AVFoundation
import Darwin
import Foundation

/// A process-scoped lease. A crash releases the lock even if session.json was never updated.
final class CaptureLease: Sendable {
    private let descriptor: Int32

    init?(directory: URL) throws {
        let path = directory.appendingPathComponent(".capture.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}

enum CaptureRecovery {
    static func hasFrames(_ url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let sample = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1) else { return false }
        do { try file.read(into: sample, frameCount: 1) } catch { return false }
        return sample.frameLength == 1
    }

    /// Core Audio finalizes the RIFF and data lengths on close. A killed writer can leave
    /// valid float samples after a zero-length data header. Repair a copy, keeping the original.
    static func recover(_ url: URL) throws -> URL? {
        if hasFrames(url) { return url }
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        guard size > 44, size - 8 <= UInt32.max else { return nil }
        try input.seek(toOffset: 0)
        let header = try input.read(upToCount: 65536) ?? Data()
        func word(_ index: Int, bytes: Int) -> Int {
            (0..<bytes).reduce(0) { $0 | Int(header[index + $1]) << (8 * $1) }
        }
        guard header.starts(with: "RIFF".utf8), header[8..<12].elementsEqual("WAVE".utf8) else { return nil }
        var offset = 12
        var floatMono = false
        while offset + 8 <= header.count {
            let name = header[offset..<offset + 4]
            let length = word(offset + 4, bytes: 4)
            let start = offset + 8
            if name.elementsEqual("fmt ".utf8), length >= 16, start + 16 <= header.count {
                floatMono = word(start, bytes: 2) == 3 && word(start + 2, bytes: 2) == 1 &&
                    word(start + 4, bytes: 4) == 48000 && word(start + 12, bytes: 2) == 4 &&
                    word(start + 14, bytes: 2) == 32
            }
            if name.elementsEqual("data".utf8) {
                guard floatMono, length == 0, size >= UInt64(start + 4) else { return nil }
                let payload = (size - UInt64(start)) / 4 * 4
                let temp = url.deletingLastPathComponent().appendingPathComponent(".repair-\(UUID()).wav")
                defer { try? fm.removeItem(at: temp) }
                try fm.copyItem(at: url, to: temp)
                let writer = try FileHandle(forWritingTo: temp)
                do {
                    try writer.truncate(atOffset: UInt64(start) + payload)
                    for (position, value) in [(4, UInt32(UInt64(start - 8) + payload)), (offset + 4, UInt32(payload))] {
                        var field = value.littleEndian
                        try writer.seek(toOffset: UInt64(position))
                        try writer.write(contentsOf: withUnsafeBytes(of: &field) { Data($0) })
                    }
                    try writer.close()
                } catch { try? writer.close(); throw error }
                guard hasFrames(temp) else { return nil }
                let output = url.deletingLastPathComponent().appendingPathComponent("recovered-\(UUID()).wav")
                try fm.moveItem(at: temp, to: output)
                return output
            }
            offset = start + length + length % 2
        }
        return nil
    }
}
