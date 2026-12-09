import Foundation
import Testing
@testable import TatlinKit

@Test("each writer failure stops further healthy ticks and survives finalization")
func captureWriteFailure() throws {
    for channel: WriterState.Channel in [.system, .microphone] {
        let writers = WriterState()
        let root = FileManager.default.temporaryDirectory
        writers.install(system: AudioFileWriter(url: root.appendingPathComponent("system.wav")),
                        microphone: AudioFileWriter(url: root.appendingPathComponent("mic.wav")))
        guard case .written = writers.append(to: channel, { _ in }) else {
            Issue.record("Missing success signal")
            return
        }
        let result = writers.append(to: channel) { _ in throw CocoaError(.fileWriteOutOfSpace) }
        guard case .failed(.audioWriteFailed(let name, _)) = result else {
            Issue.record("Missing write failure")
            return
        }
        #expect(name == channel.rawValue)
        for next: WriterState.Channel in [.system, .microphone] {
            guard case .ignored = writers.append(to: next, { _ in Issue.record("Append after failure") }) else {
                Issue.record("Unexpected healthy signal")
                return
            }
        }
        #expect(writers.close() != nil)
    }
}
