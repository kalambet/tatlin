import AVFoundation
import Foundation
import Testing
@testable import TatlinKit

@Suite("Capture continuation")
struct CaptureContinuationTests {
    private let id = "interrupted-meeting"

    @Test("Resumed audio stays aligned through crash recovery and exports once")
    func resumeAndExport() async throws {
        let store = try fixture()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let initial = try store.load(id: id)
        let part1 = try withLease(store) {
            let part = try store.beginContinuation(initial)
            #expect(try store.resumable().isEmpty)
            #expect(throws: CaptureError.self) { try store.beginContinuation(store.load(id: id)) }
            try writeMarker(0.25, frames: 48_000, to: url(store, part.system))
            try writeMarker(0.5, frames: 96_000, to: url(store, part.mic))
            // Simulate process loss with the microphone WAV header unfinalised.
            let mic = url(store, part.mic)
            var data = try Data(contentsOf: mic)
            let header = try #require(data.range(of: Data("data".utf8)))
            data.replaceSubrange(header.upperBound..<header.upperBound + 4, with: [0, 0, 0, 0])
            try data.write(to: mic)
            return part
        }
        let recovered = try #require(store.resumable().first)
        #expect(recovered.canResumeRecording)
        #expect(recovered.captureParts?.first?.id == part1.id)
        #expect(recovered.captureParts?.first?.mic != part1.mic)
        #expect(recovered.createdAt == initial.createdAt)

        let part2 = try withLease(store) {
            let part = try store.beginContinuation(recovered)
            try writeMarker(-0.25, frames: 96_000, to: url(store, part.system))
            try writeMarker(-0.5, frames: 48_000, to: url(store, part.mic))
            #expect(try store.finishCapture(id: id, interrupted: false))
            return part
        }
        let stopped = try store.load(id: id)
        #expect(!stopped.canResumeRecording)
        #expect(stopped.endedAt != nil)
        let partDigests = try [initial.systemAudioFile, part1.system, part1.mic, part2.system, part2.mic].map {
            try FileDigest.sha256(at: url(store, $0))
        }

        let event = EventSnapshot(title: "Recovered session", attendees: [])
        var choice = RecordingName(state: .chooseEvent([event], unavailable: []))
        try store.saveRecordingName(choice, for: id)
        let pipeline = BatchPipeline(store: store, asr: StubASREngine(), diarizer: StubDiarizer(),
                                     llm: StubLLMEngine(), config: .init(audioSource: .merged))
        await #expect(throws: RecordingNameError.self) { try await pipeline.run(sessionID: id, fromStage: .output) }
        #expect(try store.load(id: id).captureParts?.count == 2)
        choice.state = .decided(title: event.title, event: event)
        try store.saveRecordingName(choice, for: id)

        let output = try await pipeline.run(sessionID: id, fromStage: .output)
        let final = try store.load(id: id)
        #expect(final.id == initial.id)
        #expect(final.event?.title == event.title)
        #expect(final.endedAt == stopped.endedAt)
        #expect(final.captureParts == nil)
        #expect(final.lastExport?.sha256 == (try FileDigest.sha256(at: output)))
        #expect(try String(contentsOf: output, encoding: .utf8).contains("# Recovered session"))
        #expect(try store.resumable().isEmpty)
        let system = try AVAudioFile(forReading: url(store, final.systemAudioFile))
        let mic = try AVAudioFile(forReading: url(store, final.micAudioFile))
        #expect(system.length == 336_000 && mic.length == system.length)
        // Legacy session had no mic. The shorter continuation channels receive zero
        // padding, and both files place the later markers on the same timeline.
        #expect(try markers(system, at: [0, 144_000, 192_000, 240_000, 335_999]) == [0.125, 0.25, 0, -0.25, -0.25])
        #expect(try markers(mic, at: [0, 144_000, 192_000, 240_000, 335_999]) == [0, 0.5, 0.5, -0.5, 0])
        #expect(try [initial.systemAudioFile, part1.system, part1.mic, part2.system, part2.mic].map {
            try FileDigest.sha256(at: url(store, $0))
        } == partDigests)
        let retry = try await pipeline.run(sessionID: id, fromStage: .output)
        #expect(retry == output)
        #expect(try store.load(id: id).systemAudioFile == final.systemAudioFile)
        #expect(try RecordingStorage(store: store).rows().first?.removableBytes ?? 0 > 0)
        try RecordingStorage(store: store).removeAudio(id: id)
        #expect(!FileManager.default.fileExists(atPath: url(store, part1.mic).path))
        #expect(FileManager.default.fileExists(atPath: output.path))
    }

    @Test("Empty start and a failed join preserve the original audio and allow retry")
    func retry() throws {
        let store = try fixture()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let old = try store.load(id: id)
        let original = try FileDigest.sha256(at: url(store, old.systemAudioFile))
        try withLease(store) {
            _ = try store.beginContinuation(old)
            #expect(try store.finishCapture(id: id, interrupted: true))
        }
        let retryable = try #require(store.resumable().first)
        #expect(retryable.canResumeRecording && retryable.captureParts == nil)
        #expect(retryable.endedAt == old.endedAt)
        let part = try withLease(store) {
            let part = try store.beginContinuation(retryable)
            try writeMarker(0.25, frames: 48_000, to: url(store, part.system))
            #expect(try store.finishCapture(id: id, interrupted: true))
            return part
        }
        let obstruction = url(store, "joined-\(part.id)-mic.wav")
        try FileManager.default.createDirectory(at: obstruction, withIntermediateDirectories: false)
        try withLease(store) {
            #expect(throws: (any Error).self) { try store.joinCaptureParts(for: id) }
        }
        let pending = try store.load(id: id)
        #expect(pending.captureParts?.count == 1)
        #expect(pending.systemAudioFile == old.systemAudioFile)
        #expect(try FileDigest.sha256(at: url(store, old.systemAudioFile)) == original)
        try FileManager.default.removeItem(at: obstruction)
        // A simulated crash after writing one output leaves its path reusable.
        try writeMarker(0.9, frames: 480, to: url(store, "joined-\(part.id)-system.wav"))
        try withLease(store) { try store.joinCaptureParts(for: id) }
        let recovered = try store.load(id: id)
        #expect(recovered.captureParts == nil)
        #expect(try AVAudioFile(forReading: url(store, recovered.systemAudioFile)).length == 192_000)
    }

    @Test("Finished and previously exported sessions only offer finalisation")
    func eligibility() throws {
        let store = try fixture()
        defer { try? FileManager.default.removeItem(at: store.root) }
        var session = try store.load(id: id)
        #expect(session.canResumeRecording)
        session.captureStatus = .finished
        #expect(!session.canResumeRecording)
        session.captureStatus = .interrupted
        session.lastExport = .init(url: store.root.appendingPathComponent("prior.md"), sha256: "receipt")
        #expect(!session.canResumeRecording)
        try store.write(session)
        #expect(try store.resumable().map(\.id) == [id])
    }

    @Test("Finalise and another recorder cannot open a live continuation")
    func captureAndExportAreExclusive() async throws {
        let store = try fixture()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let lease = try #require(try CaptureLease(directory: store.directory(for: id)))
        defer { withExtendedLifetime(lease) {} }
        _ = try store.beginContinuation(store.load(id: id))

        let pipeline = BatchPipeline(store: store, asr: StubASREngine(), diarizer: StubDiarizer(),
                                     llm: StubLLMEngine(), config: .init(audioSource: .merged))
        await #expect(throws: CaptureError.self) {
            try await pipeline.run(sessionID: id, fromStage: .output)
        }
        await #expect(throws: CaptureError.self) {
            try await SCStreamRecorder().resume(sessionID: id, store: store)
        }
        #expect(try store.load(id: id).captureStatus == .recording)
        #expect(try store.resumable().isEmpty)
    }

    private func fixture() throws -> SessionStore {
        let store = try SessionStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        // A very old capture must resume without an enormous wall-clock gap in the WAVs.
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var session = Session(id: id, createdAt: start, endedAt: start.addingTimeInterval(3),
                              title: "Original meeting", completedStages: [.capture])
        session.captureStatus = .interrupted
        _ = try store.create(session)
        try writeMarker(0.125, frames: 144_000, to: url(store, session.systemAudioFile))
        return store
    }

    private func withLease<T>(_ store: SessionStore, do work: () throws -> T) throws -> T {
        let lease = try #require(try CaptureLease(directory: store.directory(for: id)))
        return try withExtendedLifetime(lease, work)
    }

    private func url(_ store: SessionStore, _ name: String) -> URL {
        store.artifactURL(for: id, named: name)
    }

    private func writeMarker(_ value: Float, frames: AVAudioFrameCount, to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        pcm.frameLength = frames
        pcm.floatChannelData![0].update(repeating: value, count: Int(frames))
        let writer = AudioFileWriter(url: url)
        try writer.open()
        defer { writer.close() }
        try writer.append(pcm)
    }

    private func markers(_ file: AVAudioFile, at frames: [AVAudioFramePosition]) throws -> [Float] {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1))
        return try frames.map { frame in
            file.framePosition = frame
            try file.read(into: buffer, frameCount: 1)
            return buffer.floatChannelData![0][0]
        }
    }
}
