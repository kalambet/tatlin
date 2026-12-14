import AVFoundation
import Foundation
import Testing
@testable import TatlinKit

/// Thread-safe collector for the `@Sendable` progress callback.
private final class StageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stages: Set<PipelineStage> = []
    func record(_ s: PipelineStage) { lock.lock(); stages.insert(s); lock.unlock() }
    func snapshot() -> Set<PipelineStage> { lock.lock(); defer { lock.unlock() }; return stages }
}

@Suite("BatchPipeline")
struct BatchPipelineTests {

    // MARK: - Fixtures

    /// Write a mono float32 WAV at `sampleRate`. `loudRange` (seconds) gets a tone; the rest
    /// is silence — used to give the mic channel owner energy only in [0,4].
    private func writeWAV(_ url: URL, sampleRate: Double, duration: Double, loudRange: ClosedRange<Double>?) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(sampleRate * duration)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let ch = buffer.floatChannelData![0]
        for i in 0..<Int(frames) {
            let t = Double(i) / sampleRate
            if let r = loudRange, r.contains(t) {
                ch[i] = Float(0.5 * sin(2 * Double.pi * 220 * t))
            } else if loudRange == nil {
                ch[i] = Float(0.5 * sin(2 * Double.pi * 220 * t))  // fully voiced
            } else {
                ch[i] = 0
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    private func makeSession() throws -> (store: SessionStore, id: String, root: URL) {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tatlin-pipe-\(UUID().uuidString)", isDirectory: true)
        let store = try SessionStore(root: root)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let id = Session.makeID(for: date)
        let event = EventSnapshot(title: "Stub Meeting", attendees: [Attendee(name: "Anna")])
        var session = Session(id: id, createdAt: date, title: "Stub Meeting", event: event)
        session.completedStages = [.capture]
        let dir = try store.create(session)
        // System audio (full 8 s voiced) + mic audio (owner energy only in [0,4]).
        try writeWAV(dir.appendingPathComponent(session.systemAudioFile), sampleRate: 48_000, duration: 8, loudRange: nil)
        try writeWAV(dir.appendingPathComponent(session.micAudioFile), sampleRate: 48_000, duration: 8, loudRange: 0...4)
        return (store, id, root)
    }

    /// These tests were written for the original single-channel pipeline (one transcript.json,
    /// owner attribution via mic VAD). The default config switched to `.merged` (M2.9) in
    /// 2026-06-20; pin the legacy tests to `.system` so they keep validating the path they
    /// were written for. The new dual-channel surface gets its own test below.
    private func pipeline(_ store: SessionStore, audioSource: BatchPipeline.AudioSource = .system) -> BatchPipeline {
        BatchPipeline(
            store: store, asr: StubASREngine(), diarizer: StubDiarizer(), llm: StubLLMEngine(),
            config: .init(audioSource: audioSource)
        )
    }

    // MARK: - Tests

    @Test("resampling replaces a partial legacy cache and invalidates a changed source")
    func staleResamplingCache() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = store.directory(for: id)
        let cache = dir.appendingPathComponent("raw-system-16k.wav")
        try writeWAV(cache, sampleRate: 16_000, duration: 0.1, loudRange: nil)
        _ = try await pipeline(store).run(sessionID: id)
        #expect(try AVAudioFile(forReading: cache).length == 128_000)
        try writeWAV(dir.appendingPathComponent("raw-system.wav"), sampleRate: 48_000, duration: 1, loudRange: nil)
        _ = try await pipeline(store).run(sessionID: id)
        #expect(try AVAudioFile(forReading: cache).length == 16_000)
    }

    @Test("end-to-end run produces parseable notes and marks every stage complete")
    func endToEnd() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }

        let seen = StageRecorder()
        let outURL = try await pipeline(store).run(sessionID: id) { p in seen.record(p.stage) }

        // Output file exists and is well-formed Markdown.
        let md = try String(contentsOf: outURL, encoding: .utf8)
        #expect(md.contains("## TL;DR"))
        #expect(md.contains("## Transcript"))
        #expect(md.contains("source: Tatlin"))

        // Every pipeline stage marked complete.
        let session = try store.load(id: id)
        for stage in PipelineStage.allCases where stage != .capture {
            #expect(session.completedStages.contains(stage), "stage \(stage) not completed")
        }

        // Intermediate artifacts written.
        let dir = store.directory(for: id)
        for artifact in ["transcript.json", "diarization.json", "aligned.json", "notes.md"] {
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(artifact).path))
        }
        #expect(seen.snapshot().contains(.output))
    }

    @Test("merged (M2.9) writes both channel transcripts and produces parseable notes")
    func mergedDualChannel() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }

        let outURL = try await pipeline(store, audioSource: .merged).run(sessionID: id)
        let md = try String(contentsOf: outURL, encoding: .utf8)
        #expect(md.contains("## TL;DR"))
        #expect(md.contains("## Transcript"))

        let dir = store.directory(for: id)
        // Dual-channel layout: separate transcript files, no legacy transcript.json.
        for artifact in ["transcript-system.json", "transcript-mic.json", "diarization.json", "aligned.json", "notes.md"] {
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(artifact).path),
                    "expected \(artifact) to be written under \(dir.path)")
        }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path),
                "legacy transcript.json should not be written in .merged mode")
    }

    @Test("An interrupted recording resumes after a calendar choice and exports both channels")
    func interruptedCaptureResumesAndExports() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }
        var session = try store.load(id: id)
        session.captureStatus = .recording
        session.completedStages = []
        try store.write(session)
        let event = EventSnapshot(title: "Recovered meeting", attendees: [])
        var name = RecordingName(state: .chooseEvent([event, .init(title: "Other meeting", attendees: [])],
                                                     unavailable: []))
        try store.saveRecordingName(name, for: id)

        #expect(try store.finishCapture(id: id, interrupted: true))
        let recovered = try #require(store.resumable().first)
        #expect(recovered.id == id)
        #expect(recovered.captureStatus == .interrupted)
        #expect(recovered.completedStages == [.capture])
        for file in [recovered.systemAudioFile, recovered.micAudioFile] {
            let url = store.artifactURL(for: id, named: file)
            #expect(try AVAudioFile(forReading: url).length == 384_000)
        }
        let originalDigests = try [recovered.systemAudioFile, recovered.micAudioFile].map {
            try FileDigest.sha256(at: store.artifactURL(for: id, named: $0))
        }

        let pipeline = pipeline(store, audioSource: .merged)
        await #expect(throws: RecordingNameError.self) {
            try await pipeline.run(sessionID: id, fromStage: .output)
        }
        name.state = .decided(title: event.title, event: event)
        try store.saveRecordingName(name, for: id)
        let output = try await pipeline.run(sessionID: id, fromStage: .output)
        let note = try String(contentsOf: output, encoding: .utf8)
        #expect(note.contains("# Recovered meeting"))
        #expect(note.contains("## Transcript"))
        for file in ["transcript-system.json", "transcript-mic.json"] {
            let transcript = try Data(contentsOf: store.artifactURL(for: id, named: file))
            #expect(!transcript.isEmpty)
        }
        let receipt = try #require(store.load(id: id).lastExport)
        #expect(receipt.url == output)
        #expect(receipt.sha256 == (try FileDigest.sha256(at: output)))
        #expect(try [recovered.systemAudioFile, recovered.micAudioFile].map {
            try FileDigest.sha256(at: store.artifactURL(for: id, named: $0))
        } == originalDigests)
        #expect(try store.resumable().isEmpty)
    }

    @Test("silent channels preserve the other transcript and explain its coverage")
    func mergedSilence() async throws {
        for quiet in [Set(["mic"]), Set(["system"]), Set(["mic", "system"])] {
            let (store, id, root) = try makeSession()
            defer { try? FileManager.default.removeItem(at: root) }
            let pipeline = BatchPipeline(store: store, asr: SelectiveASR(quiet: quiet),
                                         diarizer: StubDiarizer(), llm: StubLLMEngine(),
                                         config: .init(audioSource: .merged))
            let output = try await pipeline.run(sessionID: id)
            let note = try String(contentsOf: output, encoding: .utf8)
            if quiet.count == 2 {
                #expect(note.contains("No speech was transcribed."))
                #expect(!note.contains("- [ ]"))
                #expect(!note.contains("Welcome everyone"))
            } else {
                #expect(note.contains("Welcome everyone"))
                if quiet.contains("system") {
                    #expect(note.contains("No speech was transcribed from system audio."))
                    #expect(note.contains("**You:**"))
                } else {
                    #expect(note.contains("No speech was transcribed from the microphone."))
                    #expect(!note.contains("**You:**"))
                }
            }
        }
    }

    @Test("missing system audio keeps microphone speech while malformed system audio fails")
    func unavailableChannel() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = store.artifactURL(for: id, named: "raw-system.wav")
        try FileManager.default.removeItem(at: source)
        let runner = pipeline(store, audioSource: .merged)
        let output = try await runner.run(sessionID: id)
        let note = try String(contentsOf: output, encoding: .utf8)
        #expect(note.contains("System audio was unavailable."))
        #expect(note.contains("**You:**"))
        try Data("invalid WAV".utf8).write(to: source)
        await #expect(throws: (any Error).self) { try await runner.run(sessionID: id) }
    }

    @Test("owner anchor relabels the mic-aligned cluster to the owner name")
    func ownerAnchor() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }

        let outURL = try await pipeline(store).run(sessionID: id)
        let md = try String(contentsOf: outURL, encoding: .utf8)
        // Mic energy in [0,4] overlaps Speaker 1's turn → owner anchor → "You" in the transcript.
        #expect(md.contains("**You:**"))
        // LLM proposed Anna (inferred) for Speaker 2 (on roster) → applied.
        #expect(md.contains("Anna (inferred)"))
    }

    @Test("vault export retains edits, keeps legacy files, and separates sessions and series")
    func preservesVaultNotes() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("vault", isDirectory: true)
        let pipeline = BatchPipeline(store: store, asr: StubASREngine(), diarizer: StubDiarizer(),
                                     llm: StubLLMEngine(), config: .init(vaultDirectory: vault, audioSource: .system))
        let legacy = vault.appendingPathComponent("Stub Meeting/Stub Meeting.md")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("legacy".utf8).write(to: legacy)
        let first = try await pipeline.run(sessionID: id)
        #expect(try await pipeline.run(sessionID: id, fromStage: .output) == first)
        try Data("user edit".utf8).write(to: first)
        let recovery = try await pipeline.run(sessionID: id, fromStage: .output)
        #expect(recovery != first)
        #expect(try await pipeline.run(sessionID: id, fromStage: .output) == recovery)
        var original = try store.load(id: id)
        for day in 1...2 {
            original.createdAt.addTimeInterval(86400)
            original.id = Session.makeID(for: original.createdAt)
            original.lastExport = nil
            if day == 2 { original.event?.seriesID = "independent series" }
            let directory = try store.create(original)
            for name in [original.micAudioFile, original.systemAudioFile] {
                try FileManager.default.copyItem(at: store.artifactURL(for: id, named: name),
                                                 to: directory.appendingPathComponent(name))
            }
            let other = try await pipeline.run(sessionID: original.id)
            #expect(other != first)
            #expect((other.deletingLastPathComponent() == first.deletingLastPathComponent()) == (day == 1))
        }
        #expect(try String(contentsOf: first, encoding: .utf8) == "user edit")
        #expect(try String(contentsOf: legacy, encoding: .utf8) == "legacy")
    }

    @Test("resuming each interrupted stage matches a fresh replay")
    func resumeEachStage() async throws {
        for stage in PipelineStage.allCases where stage != .capture {
            let (store, id, root) = try makeSession()
            defer { try? FileManager.default.removeItem(at: root) }
            let pipe = pipeline(store, audioSource: .merged)
            let first = try await pipe.run(sessionID: id)
            let expected = try Data(contentsOf: first)
            var interrupted = try store.load(id: id)
            interrupted.completedStages = Set(PipelineStage.allCases.prefix { $0 != stage })
            try store.write(interrupted)
            let recorder = StageRecorder()
            let output = try await pipe.run(sessionID: id, fromStage: .output) { recorder.record($0.stage) }
            #expect(try Data(contentsOf: output) == expected)
            #expect(recorder.snapshot() == Set(PipelineStage.allCases.drop { $0 != stage }))
        }
    }

    @Test("a new ASR preprocessing revision invalidates existing transcription")
    func preprocessingRevisionInvalidatesTranscription() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await pipeline(store).run(sessionID: id)
        let updated = BatchPipeline(store: store, asr: RevisedASR(), diarizer: StubDiarizer(),
                                    llm: StubLLMEngine(), config: .init(audioSource: .system))
        let seen = StageRecorder()
        _ = try await updated.run(sessionID: id, fromStage: .output) { seen.record($0.stage) }
        #expect(seen.snapshot().contains(.transcription))
        let retry = StageRecorder()
        _ = try await updated.run(sessionID: id, fromStage: .output) { retry.record($0.stage) }
        #expect(retry.snapshot() == [.output])
    }

    @Test("changed settings, corrupt artifacts, and legacy sessions rewind safely")
    func invalidateCheckpoints() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }
        let pipe = pipeline(store, audioSource: .merged)
        _ = try await pipe.run(sessionID: id)
        let changed = BatchPipeline(store: store, asr: StubASREngine(), diarizer: StubDiarizer(), llm: StubLLMEngine(),
                                    config: .init(outputLanguage: .pinned("Deutsch"), audioSource: .merged))
        let settings = StageRecorder()
        _ = try await changed.run(sessionID: id, fromStage: .output) { settings.record($0.stage) }
        #expect(settings.snapshot() == [.summarization, .output])
        try Data("damaged".utf8).write(to: store.directory(for: id).appendingPathComponent("transcript-mic.json"))
        let damaged = StageRecorder()
        _ = try await changed.run(sessionID: id, fromStage: .output) { damaged.record($0.stage) }
        #expect(damaged.snapshot().contains(.transcription))
        var legacy = try store.load(id: id)
        legacy.processingCheckpoints = nil
        try store.write(legacy)
        let missing = StageRecorder()
        _ = try await changed.run(sessionID: id, fromStage: .output) { missing.record($0.stage) }
        #expect(missing.snapshot().contains(.transcription))
    }

    @Test("out-of-order series processing uses earlier context and preserves the latest state")
    func chronologicalState() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = try store.load(id: id)
        let vault = root.appendingPathComponent("vault")
        let config = BatchPipeline.Config(vaultDirectory: vault, audioSource: .system)
        for day in [3, 1, 2, 1] {
            var session = base
            session.id = "day-\(day)"
            session.title = session.id
            session.createdAt = base.createdAt.addingTimeInterval(Double(day) * 86400)
            session.event?.seriesID = "weekly"
            let directory = store.directory(for: session.id)
            if !FileManager.default.fileExists(atPath: directory.path) {
                _ = try store.create(session)
                for name in [base.micAudioFile, base.systemAudioFile] {
                    try FileManager.default.copyItem(at: store.artifactURL(for: id, named: name), to: directory.appendingPathComponent(name))
                }
            }
            let llm = SeriesProbe(day: day)
            let pipe = BatchPipeline(store: store, asr: StubASREngine(), diarizer: StubDiarizer(), llm: llm, config: config)
            let url = try await pipe.run(sessionID: session.id)
            let stateURL = url.deletingLastPathComponent().appendingPathComponent("state.md")
            #expect(try String(contentsOf: stateURL, encoding: .utf8) == "snapshot-3")
            let context = await llm.summaryInputs.joined(separator: " ")
            #expect(!context.contains("snapshot-3"))
            #expect(context.contains("snapshot-1") == (day == 2))
        }
    }

    @Test("a failed series write leaves an output-only retry")
    func seriesWriteFailure() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("vault")
        let llm = SeriesProbe(day: 1)
        let pipe = BatchPipeline(store: store, asr: StubASREngine(), diarizer: StubDiarizer(), llm: llm,
                                 config: .init(vaultDirectory: vault, audioSource: .system))
        let session = try store.load(id: id)
        let state = vault.appendingPathComponent(MarkdownComposer.seriesFolder(title: session.title, key: session.seriesKey)).appendingPathComponent("state.md")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data([1]).write(to: state.appendingPathComponent("keep"))
        await #expect(throws: (any Error).self) { try await pipe.run(sessionID: id) }
        #expect(try !store.load(id: id).completedStages.contains(.output))
        try FileManager.default.removeItem(at: state)
        let seen = StageRecorder()
        _ = try await pipe.run(sessionID: id, fromStage: .output) { seen.record($0.stage) }
        #expect(seen.snapshot() == [.output])
        #expect(try String(contentsOf: state, encoding: .utf8) == "snapshot-1")
    }

    @Test("--from-stage resume reuses on-disk artifacts")
    func resume() async throws {
        let (store, id, root) = try makeSession()
        defer { try? FileManager.default.removeItem(at: root) }

        // Full run writes all artifacts.
        _ = try await pipeline(store).run(sessionID: id)

        // Resume from alignment: should succeed reading transcript.json + diarization.json.
        let outURL = try await pipeline(store).run(sessionID: id, fromStage: .alignment)
        #expect(FileManager.default.fileExists(atPath: outURL.path))
    }
}

private struct SelectiveASR: ASREngine {
    let modelID = "selective-test-asr"
    let quiet: Set<String>
    func load() async throws {}
    func unload() async {}
    func transcribe(audioURL: URL, options: ASROptions) async throws -> Transcript {
        if quiet.contains(where: { audioURL.lastPathComponent.contains($0) }) {
            return Transcript(segments: [])
        }
        return try await StubASREngine().transcribe(audioURL: audioURL, options: options)
    }
}

private actor SeriesProbe: LLMEngine {
    nonisolated let modelID = "series-probe"
    let day: Int
    var summaryInputs: [String] = []
    init(day: Int) { self.day = day }
    func load() async throws {}
    func unload() async {}
    func complete(messages: [LLMMessage], parameters: LLMParameters) async throws -> String {
        if messages.first?.content.contains("running STATE document") == true { return "snapshot-\(day)" }
        summaryInputs.append(contentsOf: messages.map(\.content))
        return try await StubLLMEngine().complete(messages: messages, parameters: parameters)
    }
}


private struct RevisedASR: ASREngine {
    let modelID = StubASREngine().modelID
    let preprocessingRevision: String? = "revision-for-test"

    func load() async throws {}
    func unload() async {}
    func transcribe(audioURL: URL, options: ASROptions) async throws -> Transcript {
        try await StubASREngine().transcribe(audioURL: audioURL, options: options)
    }
}
