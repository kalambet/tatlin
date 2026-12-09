import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import TatlinKit

@Test("session clock preserves marker positions through reversed delivery, silence and overlap")
func captureTiming() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let system = AudioFileWriter(url: dir.appendingPathComponent("system.wav"))
    let mic = AudioFileWriter(url: dir.appendingPathComponent("mic.wav"))
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let origin = CMTime(value: 480000, timescale: 48000)
    func write(_ value: Float, at offset: Int64, into writer: AudioFileWriter, clock: CMTimebase? = nil) throws {
        let time = CMTimeAdd(origin, CMTime(value: offset, timescale: 48000))
        let hostTime = clock?.convertTime(CMTime(value: offset, timescale: 48000), to: CMClock.hostTimeClock) ?? time
        let frame = try AudioFileWriter.frameOffset(at: hostTime, origin: origin, now: hostTime)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        buffer.floatChannelData![0].update(repeating: value, count: 4)
        try writer.append(buffer, at: frame)
    }
    try system.open()
    try mic.open()
    try write(1, at: 5, into: mic)
    try write(2, at: -2, into: system)
    try write(3, at: 1, into: system)
    let replacement = try CMTimebase(sourceClock: .hostTimeClock)
    try replacement.setRateAndAnchorTime(rate: 1, anchorTime: .zero,
                                         referenceTime: CMTimeAdd(origin, CMTime(value: 10, timescale: 48000)))
    try write(4, at: 0, into: system, clock: replacement)
    try write(4, at: 0, into: mic, clock: replacement)
    system.close()
    mic.close()
    func samples(_ writer: AudioFileWriter) throws -> [Float] {
        let file = try AVAudioFile(forReading: writer.url)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 20))
        try file.read(into: pcm)
        return Array(UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength)))
    }
    #expect(try samples(system) == [2,2,3,3,3,0,0,0,0,0,4,4,4,4])
    #expect(try samples(mic) == [0,0,0,0,0,1,1,1,1,0,4,4,4,4])
}
