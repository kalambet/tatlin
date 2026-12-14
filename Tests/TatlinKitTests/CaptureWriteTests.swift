import AVFoundation
import Foundation
import Testing
@testable import TatlinKit

@Test("each writer failure stops further healthy ticks and survives finalization")
func captureWriteFailure() throws {
    for channel: WriterState.Channel in [.system, .microphone] {
        let id = UUID()
        let writers = WriterState()
        writers.activate(id)
        let root = FileManager.default.temporaryDirectory
        writers.install(system: AudioFileWriter(url: root.appendingPathComponent("system.wav")),
                        microphone: AudioFileWriter(url: root.appendingPathComponent("mic.wav")))
        guard case .written = writers.append(to: channel, stream: id, { _ in }) else {
            Issue.record("Missing success signal")
            return
        }
        let result = writers.append(to: channel, stream: id) { _ in throw CocoaError(.fileWriteOutOfSpace) }
        guard case .failed(.audioWriteFailed(let name, _)) = result else {
            Issue.record("Missing write failure")
            return
        }
        #expect(name == channel.rawValue)
        for next: WriterState.Channel in [.system, .microphone] {
            guard case .ignored = writers.append(to: next, stream: id, { _ in Issue.record("Append after failure") }) else {
                Issue.record("Unexpected healthy signal")
                return
            }
        }
        #expect(writers.close() != nil)
    }
}

@Test("PCM activity counts new samples after timeline padding and overlap trimming")
func measuredSourceSamples() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
    pcm.frameLength = 480
    let samples = try #require(pcm.floatChannelData)[0]
    samples.update(repeating: 0.02, count: 480)
    let writer = AudioFileWriter(url: url)
    try writer.open()
    #expect(try writer.append(pcm, at: 48_000, measure: true) == true)
    #expect(try writer.append(pcm, at: 48_000, measure: true) == nil)
    samples.advanced(by: 240).update(repeating: 0.001, count: 240)
    #expect(try writer.append(pcm, at: 48_240, measure: true) == false)
    writer.close()
    #expect(try AVAudioFile(forReading: url).length == 48_720)
}

@Test("retired stream callbacks cannot write to the replacement stream")
func staleStream() {
    let writers = WriterState()
    let old = UUID()
    writers.activate(old)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("unused.wav")
    writers.install(system: AudioFileWriter(url: url), microphone: AudioFileWriter(url: url))
    let current = UUID()
    writers.activate(current)
    guard case .ignored = writers.append(to: .system, stream: old, { _ in Issue.record("Stale append") }) else {
        Issue.record("Stale callback reported healthy")
        return
    }
    guard case .written = writers.append(to: .system, stream: current, { _ in }) else {
        Issue.record("Current callback dropped")
        return
    }
}
