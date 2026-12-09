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
