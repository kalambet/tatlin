import Darwin
import AVFoundation
import Foundation
import CryptoKit

/// Stage 2–7 orchestrator (M2.8, ADR-10/11). Drives a `Session` through transcription →
/// diarization → alignment → speaker-ID → summarization → output using **injected** engines
/// (so it never imports MLX/FluidAudio) sequenced through a `ModelHost` for residency.
///
/// Each stage writes its artifact to the session dir and calls `store.markCompleted(_:)`, so
/// the run is fully re-runnable from any checkpoint via `--from-stage` (crash safety, Q7).
public struct BatchPipeline: Sendable {

    // MARK: - Dependencies

    public let store: SessionStore
    public let asr: any ASREngine
    public let diarizer: any DiarizerEngine
    public let llm: any LLMEngine
    public let host: ModelHost
    public let config: Config

    public init(
        store: SessionStore,
        asr: any ASREngine,
        diarizer: any DiarizerEngine,
        llm: any LLMEngine,
        host: ModelHost = ModelHost(),
        config: Config = Config()
    ) {
        self.store = store
        self.asr = asr
        self.diarizer = diarizer
        self.llm = llm
        self.host = host
        self.config = config
    }

    // MARK: - Config

    /// Which captured channel feeds ASR + diarization.
    public enum AudioSource: String, Sendable, CaseIterable {
        /// Remote meeting (M2.9): ASR both channels and merge on the timeline. Owner words
        /// come from the mic transcript; non-owner words come from the system-channel
        /// transcript aligned against the system-channel diarization. The new default.
        case merged
        /// System-audio channel only (advanced). Loses the owner's voice in remote meetings
        /// because the local mic doesn't bleed into the system output.
        case system
        /// Microphone channel only — in-person meetings where everyone is captured by the
        /// mic and the system channel is silent. Owner-mic VAD is disabled in this mode (the
        /// mic is no longer owner-exclusive); owner identity falls back to enrollment/LLM.
        case mic
    }

    public struct Config: Sendable {
        public var outputLanguage: SummaryPrompt.OutputLanguage
        public var ownerName: String
        public var ownerLabel: String
        public var enrollmentThreshold: Double
        /// Destination vault directory for the final `.md`. Defaults to the session dir.
        public var vaultDirectory: URL?
        public var llmParameters: LLMParameters
        /// Channel that feeds ASR + diarization. Defaults to `.system`.
        public var audioSource: AudioSource
        /// Spoken-language hint for ASR (e.g. "English", "German"). `nil` lets the engine use
        /// its own default. Set from Settings → Spoken language; without it non-English
        /// meetings are biased toward the engine default (ml-reviewer #2).
        public var languageHint: String?
        /// Wall-clock ceiling for a single LLM completion. A stalled generation fails the job
        /// (and unblocks the serial processing queue) instead of hanging forever (ml-reviewer
        /// #5). Generous by default — normal generation is bounded by `maxTokens`.
        public var llmTimeoutSeconds: TimeInterval

        public init(
            outputLanguage: SummaryPrompt.OutputLanguage = .matchMeeting,
            ownerName: String = "You",
            ownerLabel: String = "Owner",
            enrollmentThreshold: Double = 0.7,
            vaultDirectory: URL? = nil,
            llmParameters: LLMParameters = LLMParameters(),
            audioSource: AudioSource = .merged,
            languageHint: String? = nil,
            llmTimeoutSeconds: TimeInterval = 600
        ) {
            self.outputLanguage = outputLanguage
            self.ownerName = ownerName
            self.ownerLabel = ownerLabel
            self.enrollmentThreshold = enrollmentThreshold
            self.vaultDirectory = vaultDirectory
            self.llmParameters = llmParameters
            self.audioSource = audioSource
            self.languageHint = languageHint
            self.llmTimeoutSeconds = llmTimeoutSeconds
        }
    }

    /// Progress emitted as each stage starts/finishes (simple `@Sendable` callback, M2.8).
    public struct Progress: Sendable {
        public var stage: PipelineStage
        public var message: String
    }

    public typealias ProgressHandler = @Sendable (Progress) -> Void

    // MARK: - Run

    /// Run Stages 2–7 for `sessionID`, optionally resuming from `fromStage` (stages before it
    /// are read from disk, not recomputed). Returns the final vault `.md` URL.
    @discardableResult
    public func run(
        sessionID: String,
        fromStage requestedStage: PipelineStage = .transcription,
        progress: ProgressHandler = { _ in }
    ) async throws -> URL {
        let dir = store.directory(for: sessionID)
        guard let lease = try CaptureLease(directory: dir) else { throw CaptureError.sessionInUse }
        defer { withExtendedLifetime(lease) {} }
        // Respect pending calendar decisions before doing any work to join the audio.
        if try store.recordingName(for: sessionID)?.state.waitsForCalendar == true {
            throw RecordingNameError.awaitingCalendar
        }
        try store.joinCaptureParts(for: sessionID)
        let session = try store.applyRecordingName(to: store.load(id: sessionID))

        let series = try loadSeriesContext(for: session)
        let inputs = try checkpointInputs(session, directory: dir, series: series)
        let artifacts: [PipelineStage: [String]] = [
            .transcription: config.audioSource == .merged ? ["transcript-system.json", "transcript-mic.json"] : ["transcript.json"],
            .diarization: ["diarization.json"], .alignment: ["aligned.json"], .speakerID: [],
            .summarization: ["notes.md", "summary.json"]
        ]
        func checkpoint(_ stage: PipelineStage) throws -> Session.ProcessingCheckpoint {
            let hashes = try (artifacts[stage] ?? []).map { name in
                (name, try FileDigest.sha256(at: dir.appendingPathComponent(name)))
            }
            return .init(inputs: inputs[stage] ?? [], artifacts: Dictionary(uniqueKeysWithValues: hashes))
        }
        let requested = requestedStage == .capture ? PipelineStage.transcription : requestedStage
        var fromStage = requested
        for stage in PipelineStage.allCases where stage != .capture && order(stage) < order(requested) {
            guard session.completedStages.contains(stage),
                  let previous = session.processingCheckpoints?[stage.rawValue],
                  let current = try? checkpoint(stage), current == previous else {
                fromStage = stage
                break
            }
        }
        var pending = session
        for stage in PipelineStage.allCases where shouldRun(stage, from: fromStage) {
            pending.completedStages.remove(stage)
            pending.processingCheckpoints?.removeValue(forKey: stage.rawValue)
        }
        try store.write(pending)
        func finish(_ stage: PipelineStage) throws {
            var updated = try store.load(id: sessionID)
            if updated.processingCheckpoints == nil { updated.processingCheckpoints = [:] }
            updated.processingCheckpoints?[stage.rawValue] = try checkpoint(stage)
            updated.completedStages.insert(stage)
            try store.write(updated)
        }

        // A missing or header-only channel is possible after an interrupted capture.
        // Opening an existing, malformed WAV must still surface its decoder error.
        func available(_ filename: String) throws -> Bool {
            let url = dir.appendingPathComponent(filename)
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            return try AVAudioFile(forReading: url).length > 0
        }
        let hasSystem = try config.audioSource != .merged || available(session.systemAudioFile)
        let hasMic = try config.audioSource != .merged || available(session.micAudioFile)
        guard hasSystem || hasMic else { throw CaptureError.noRecordedAudio }

        // Stage 2 — Transcription.
        // `.merged` (M2.9) produces two transcripts (transcript-system.json + transcript-mic.json)
        // inside a single withModel block so the ASR weights load once. The single-channel
        // modes keep the legacy transcript.json filename and call shape.
        let systemTranscript: Transcript?
        let micTranscript: Transcript?
        let legacyTranscript: Transcript?
        if shouldRun(.transcription, from: fromStage) {
            progress(Progress(stage: .transcription, message: "Resampling + transcribing"))
            let asrEngine = asr
            let opts = ASROptions(languageHint: config.languageHint, wordTimestamps: true)
            switch config.audioSource {
            case .merged:
                let systemInput = hasSystem ? try resampled(session.systemAudioFile, in: dir, sessionID: sessionID) : nil
                let micInput = hasMic ? try resampled(session.micAudioFile, in: dir, sessionID: sessionID) : nil
                let (sys, mic) = try await host.withModel(
                    key: asr.modelID,
                    load: { try await asrEngine.load(); return asrEngine },
                    unload: { await $0.unload() }
                ) { engine in
                    let s: Transcript
                    if let systemInput { s = try await engine.transcribe(audioURL: systemInput, options: opts) }
                    else { s = Transcript(segments: []) }
                    let m: Transcript
                    if let micInput { m = try await engine.transcribe(audioURL: micInput, options: opts) }
                    else { m = Transcript(segments: []) }
                    return (s, m)
                }
                try writeJSON(sys, to: dir.appendingPathComponent("transcript-system.json"))
                try writeJSON(mic, to: dir.appendingPathComponent("transcript-mic.json"))
                systemTranscript = sys
                micTranscript = mic
                legacyTranscript = nil
            case .system, .mic:
                let asrInput = try resampled(primaryAudioFile(session), in: dir, sessionID: sessionID)
                let t = try await host.withModel(
                    key: asr.modelID,
                    load: { try await asrEngine.load(); return asrEngine },
                    unload: { await $0.unload() }
                ) { engine in
                    try await engine.transcribe(audioURL: asrInput, options: opts)
                }
                try writeJSON(t, to: dir.appendingPathComponent("transcript.json"))
                legacyTranscript = t
                systemTranscript = nil
                micTranscript = nil
            }
            try finish(.transcription)
        } else {
            switch config.audioSource {
            case .merged:
                systemTranscript = try readJSON(Transcript.self, from: dir.appendingPathComponent("transcript-system.json"))
                micTranscript = try readJSON(Transcript.self, from: dir.appendingPathComponent("transcript-mic.json"))
                legacyTranscript = nil
            case .system, .mic:
                legacyTranscript = try readJSON(Transcript.self, from: dir.appendingPathComponent("transcript.json"))
                systemTranscript = nil
                micTranscript = nil
            }
        }

        // Stage 3 — Diarization (+ 3b owner intervals on the mic channel).
        // For `.merged`, diarization runs on the system channel (where the non-owner speakers
        // live); the mic channel is owner-only and doesn't need diarization. ownerVAD still
        // contributes a fallback owner-anchor signal even though the mic transcript is the
        // primary owner source.
        let diarInputFile: String = config.audioSource == .merged ? session.systemAudioFile : primaryAudioFile(session)
        let diarization: Diarization
        let ownerIntervals: [WordAligner.Interval]
        if shouldRun(.diarization, from: fromStage) {
            progress(Progress(stage: .diarization, message: "Diarizing speakers"))
            if !hasSystem {
                diarization = Diarization(turns: [])
            } else {
                let diarInput = try resampled(diarInputFile, in: dir, sessionID: sessionID)
                let diarEngine = diarizer
                diarization = try await host.withModel(
                    key: diarizer.modelID,
                    load: { try await diarEngine.load(); return diarEngine },
                    unload: { await $0.unload() }
                ) { engine in
                    try await engine.diarize(audioURL: diarInput)
                }
            }
            try writeJSON(diarization, to: dir.appendingPathComponent("diarization.json"))
            ownerIntervals = ownerVAD(session: session, in: dir, sessionID: sessionID)
            try finish(.diarization)
        } else {
            diarization = try readJSON(Diarization.self, from: dir.appendingPathComponent("diarization.json"))
            ownerIntervals = ownerVAD(session: session, in: dir, sessionID: sessionID)
        }

        // Stage 4 — Alignment.
        // `.merged` interleaves the two transcripts via WordAligner.alignDual; the
        // single-channel modes go through the original align(transcript:, diarization:, …).
        let aligned: AlignedTranscript
        if shouldRun(.alignment, from: fromStage) {
            progress(Progress(stage: .alignment, message: "Aligning words to speakers"))
            switch config.audioSource {
            case .merged:
                aligned = WordAligner.alignDual(
                    micTranscript: micTranscript!,
                    systemTranscript: systemTranscript!,
                    systemDiarization: diarization,
                    ownerLabel: config.ownerLabel
                )
            case .system, .mic:
                aligned = WordAligner.align(
                    transcript: legacyTranscript!, diarization: diarization,
                    ownerIntervals: ownerIntervals, ownerLabel: config.ownerLabel
                )
            }
            try writeJSON(aligned, to: dir.appendingPathComponent("aligned.json"))
            try finish(.alignment)
        } else {
            aligned = try readJSON(AlignedTranscript.self, from: dir.appendingPathComponent("aligned.json"))
        }

        // Stage 5 — Speaker ID (owner anchor + enrolled embeddings; LLM layer applied in 6).
        // Owner anchor: when mic intervals exist, alignment already stamped those words with
        // `config.ownerLabel`, so resolve THAT label to the owner name. Otherwise fall back to
        // the diarizer label that best overlaps the mic intervals.
        let ownerAnchor: String?
        if config.audioSource == .merged || !ownerIntervals.isEmpty {
            ownerAnchor = config.ownerLabel
        } else {
            ownerAnchor = bestOverlapLabel(diarization: diarization, intervals: ownerIntervals)
        }
        let enrollment = (try? EnrollmentStore(store: store, threshold: config.enrollmentThreshold).load()) ?? [:]
        var resolution = SpeakerResolver.resolve(
            transcript: aligned,
            ownerLabel: ownerAnchor,
            ownerName: config.ownerName,
            embeddings: diarization.embeddings,
            enrollment: enrollment,
            threshold: config.enrollmentThreshold,
            proposals: [],
            roster: session.event?.attendees ?? []
        )
        if shouldRun(.speakerID, from: fromStage) {
            progress(Progress(stage: .speakerID, message: "Resolving speaker identities"))
            try finish(.speakerID)
        }

        // Stage 6 — Summarization (single-pass or map-reduce) → MeetingNotes + LLM proposals.
        // M3.9: prime the model with the series' previous notes + running state, and — on a real
        // run — refresh that running state inside the same loaded-model block.
        let summarizeStage = shouldRun(.summarization, from: fromStage)
        var notes: MeetingNotes
        var newSeriesState: String?
        for transcript in [legacyTranscript, systemTranscript, micTranscript].compactMap({ $0 }) {
            if transcript.segments.contains(where: {
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.words.isEmpty
            }) { throw MissingWordTiming() }
        }
        if !summarizeStage {
            let saved = try readJSON(SavedSummary.self, from: dir.appendingPathComponent("summary.json"))
            notes = saved.notes
            newSeriesState = saved.seriesState
        } else if !aligned.segments.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            notes = MeetingNotes(tldr: "No speech was transcribed.")
        } else {
            progress(Progress(stage: .summarization, message: "Summarizing"))
            let result = try await summarize(
                resolution.transcript, roster: session.event?.attendees ?? [],
                seriesBlock: series.promptBlock,
                stateUpdate: summarizeStage && series.folderURL != nil ? (series.priorState, session.title) : nil
            )
            notes = result.notes
            newSeriesState = result.newState
        }
        if summarizeStage && config.audioSource == .merged {
            if !hasSystem { notes.tldr += "\nSystem audio was unavailable." }
            else if !hasMic { notes.tldr += "\nMicrophone audio was unavailable." }
            else if !aligned.words.isEmpty {
                if systemTranscript?.words.isEmpty == true { notes.tldr += "\nNo speech was transcribed from system audio." }
                if micTranscript?.words.isEmpty == true { notes.tldr += "\nNo speech was transcribed from the microphone." }
            }
        }
        if summarizeStage {
            try writeNotesMarkdown(notes, to: dir.appendingPathComponent("notes.md"))
            try writeJSON(SavedSummary(notes: notes, seriesState: newSeriesState), to: dir.appendingPathComponent("summary.json"))
            try finish(.summarization)
        }

        // Re-resolve speakers now that the LLM has proposed names (layer 3), then re-attribute.
        resolution = SpeakerResolver.resolve(
            transcript: aligned,
            ownerLabel: ownerAnchor,
            ownerName: config.ownerName,
            embeddings: diarization.embeddings,
            enrollment: enrollment,
            threshold: config.enrollmentThreshold,
            proposals: notes.speakerNameProposals,
            roster: session.event?.attendees ?? []
        )

        // Stage 7 — Output: compose the vault `.md`.
        progress(Progress(stage: .output, message: "Composing notes"))
        let doc = MarkdownComposer.Document(
            title: session.title,
            date: session.createdAt,
            event: session.event,
            notes: notes,
            transcript: resolution.transcript
        )
        let markdown = MarkdownComposer.render(doc)
        let base = series.folderURL ?? config.vaultDirectory ?? dir
        let receipt = try exportNote(markdown, for: session, in: base)
        var updated = try store.load(id: sessionID)
        updated.lastExport = receipt
        try store.write(updated)
        let outURL = receipt.url
        let snapshot = Session.PublishedMeeting(seriesKey: session.seriesKey, notes: MarkdownComposer.notesBody(notes), state: newSeriesState)
        try publish(snapshot, for: updated, folder: series.folderURL)
        progress(Progress(stage: .output, message: "Wrote \(outURL.lastPathComponent)"))
        return outURL
    }

    private struct SavedSummary: Codable {
        let notes: MeetingNotes
        let seriesState: String?
    }

    private func checkpointInputs(_ session: Session, directory: URL, series: SeriesContext) throws -> [PipelineStage: [String]] {
        func digestIfPresent(_ url: URL) throws -> String {
            guard FileManager.default.fileExists(atPath: url.path) else { return "missing" }
            return try FileDigest.sha256(at: url)
        }
        func engineKey(_ id: String, manifestKey: String) -> String {
            let revision = ModelManifest.default.first { $0.key == manifestKey }?.files.first?.urlString ?? ""
            return id + "|" + revision
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let mic = try digestIfPresent(directory.appendingPathComponent(session.micAudioFile))
        let system = config.audioSource == .mic ? "" : try digestIfPresent(directory.appendingPathComponent(session.systemAudioFile))
        let source = config.audioSource
        let language = switch config.outputLanguage {
        case .matchMeeting: "match"
        case .pinned(let value): "pinned:" + value
        }
        let enrollment = try digestIfPresent(EnrollmentStore(store: store).fileURL)
        let contextHash = SHA256.hash(data: Data((series.promptBlock ?? "").utf8)).map { String(format: "%02x", $0) }.joined()
        return [
            .transcription: [source.rawValue, source == .system ? "" : mic, system, config.languageHint ?? "", engineKey(asr.modelID, manifestKey: ModelManifest.parakeet)]
                + [asr.preprocessingRevision].compactMap { $0 },
            .diarization: [engineKey(diarizer.modelID, manifestKey: ModelManifest.diarizer)],
            .alignment: [config.ownerLabel, mic],
            .speakerID: [config.ownerName, String(config.enrollmentThreshold), enrollment, try encoder.encode(session.event).base64EncodedString()],
            .summarization: [engineKey(llm.modelID, manifestKey: ModelManifest.summarizer), language, String(config.llmParameters.temperature), String(config.llmParameters.topP), String(config.llmParameters.maxTokens), contextHash, session.title, String(series.folderURL != nil)],
            .output: [config.vaultDirectory?.path ?? "", session.title, String(session.createdAt.timeIntervalSince1970)]
        ]
    }

    // MARK: - Summarization driver

    /// Stage 6 driver. `seriesBlock` (M3.9) is injected into the single-pass / reduce prompt
    /// for continuity; for map-reduce it's added at the reduce step only, to stay in budget.
    /// When `stateUpdate` is set, the running `state.md` is refreshed in the *same* loaded-model
    /// block (no second 30B reload) and returned alongside the notes.
    private func summarize(
        _ transcript: AlignedTranscript,
        roster: [Attendee],
        seriesBlock: String?,
        stateUpdate: (current: String?, title: String)?
    ) async throws -> (notes: MeetingNotes, newState: String?) {
        // M3.9: the series-continuity block rides in the single-pass / reduce prompt, so reserve
        // its budget when deciding single-pass vs map-reduce (ml-reviewer #8).
        let reserved = seriesBlock.map(TranscriptChunker.estimateTokens) ?? 0
        let chunks = TranscriptChunker.plan(transcript, reservedTokens: reserved)
        let detected = transcript.language
        let engine = llm
        let params = config.llmParameters
        let lang = config.outputLanguage

        let (raw, newState): (String, String?) = try await host.withModel(
            key: llm.modelID,
            load: { try await engine.load(); return engine },
            unload: { await $0.unload() }
        ) { llm in
            let summaryRaw: String
            if chunks.count <= 1 {
                let body = chunks.first.map(TranscriptChunker.render) ?? ""
                let messages = SummaryPrompt.map(transcriptBody: body, roster: roster, language: lang, detectedLanguage: detected, series: seriesBlock)
                summaryRaw = try await complete(llm, messages, params, language: lang)
            } else {
                // Map-reduce: summarize each chunk, then reduce (series context at reduce only).
                var partials: [String] = []
                for (i, chunk) in chunks.enumerated() {
                    let messages = SummaryPrompt.map(
                        transcriptBody: TranscriptChunker.render(chunk), roster: roster,
                        language: lang, detectedLanguage: detected, chunkIndex: i, chunkCount: chunks.count
                    )
                    partials.append(try await generate(llm, messages, params))
                }
                let reduceMessages = SummaryPrompt.reduce(partials: partials, roster: roster, language: lang, detectedLanguage: detected, series: seriesBlock)
                summaryRaw = try await complete(llm, reduceMessages, params, language: lang)
            }
            // Stage 6b — fold this meeting into the running series state, same loaded model.
            var newState: String?
            if let stateUpdate {
                let notesMarkdown = MarkdownComposer.notesBody(NotesParser.parse(summaryRaw, language: detected))
                let stateMessages = SummaryPrompt.updateState(
                    currentState: stateUpdate.current, meetingTitle: stateUpdate.title,
                    meetingNotes: notesMarkdown, language: lang
                )
                newState = try await generate(llm, stateMessages, LLMParameters(maxTokens: 1500))
            }
            return (summaryRaw, newState)
        }
        return (NotesParser.parse(raw, language: detected), newState)
    }

    // MARK: - Bounded LLM completion (ml-reviewer #5)

    /// One LLM completion bounded by `config.llmTimeoutSeconds`. A stalled generation throws
    /// (failing the job and unblocking the serial processing queue) instead of hanging forever.
    /// Every Stage-6 completion routes through here.
    private func generate(_ llm: any LLMEngine, _ messages: [LLMMessage], _ parameters: LLMParameters) async throws -> String {
        try await Self.withTimeout(seconds: config.llmTimeoutSeconds) {
            try await llm.complete(messages: messages, parameters: parameters)
        }
    }

    private struct MissingWordTiming: LocalizedError {
        var errorDescription: String? { "Speech was transcribed without the timing needed for speaker alignment." }
    }

    private struct LLMTimeoutError: Error, Sendable { let seconds: TimeInterval }

    /// Race `operation` against a wall-clock deadline. On timeout the operation task is cancelled
    /// and `LLMTimeoutError` is thrown. Cooperative: mlx-swift-lm checks `Task` cancellation
    /// between tokens, so a live generation stops at the next token and frees its buffers before
    /// the model is unloaded. If an engine ignores cancellation, structured-concurrency cleanup
    /// still awaits it (bounded by `maxTokens`) — deliberate, since abandoning a live MLX call
    /// while its model is being unloaded would be a use-after-free.
    private static func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw LLMTimeoutError(seconds: seconds)
            }
            guard let result = try await group.next() else {
                throw LLMTimeoutError(seconds: seconds)
            }
            group.cancelAll()
            return result
        }
    }

    /// Complete + one validator-driven repair pass (research Q6).
    private func complete(_ llm: any LLMEngine, _ messages: [LLMMessage], _ params: LLMParameters, language: SummaryPrompt.OutputLanguage) async throws -> String {
        let first = try await generate(llm, messages, params)
        let problems = NotesParser.validate(first)
        guard !problems.isEmpty else { return first }
        let repairMessages = SummaryPrompt.repair(previousOutput: first, problems: problems, language: language)
        let repaired = try await generate(llm, repairMessages, params)
        // Keep the repair only if it actually validates; else fall back to the first attempt.
        return NotesParser.validate(repaired).isEmpty ? repaired : first
    }

    // MARK: - Owner-mic VAD (Stage 3b)

    /// High-precision owner speech intervals from the mic channel. A simple energy-gate VAD:
    /// frames whose RMS exceeds a fraction of the file's peak RMS are "speech" (documented
    /// heuristic stub — research Q4/Q5; the production VAD lives in the diarizer target).
    /// Returns [] when the mic file is absent or silent.
    private func ownerVAD(session: Session, in dir: URL, sessionID: String) -> [WordAligner.Interval] {
        // Only meaningful when the mic is a separate owner-only channel. In `.mic` mode the
        // mic IS the primary source (everyone in the room), so it can't anchor the owner.
        // `.merged` runs mic-channel ASR directly and doesn't need VAD intervals for the
        // canonical owner attribution, but a fallback owner-anchor signal is still nice for
        // SpeakerID when the mic transcript is empty.
        guard config.audioSource == .system || config.audioSource == .merged else { return [] }
        let micURL = dir.appendingPathComponent(session.micAudioFile)
        guard FileManager.default.fileExists(atPath: micURL.path) else { return [] }
        guard let file = try? AVAudioFile(forReading: micURL) else { return [] }
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              (try? file.read(into: buffer)) != nil,
              let samples = buffer.floatChannelData?[0]
        else { return [] }

        let n = Int(buffer.frameLength)
        let sr = format.sampleRate
        let windowFrames = max(1, Int(sr * 0.1))  // 100 ms windows.

        // First pass: per-window RMS + global peak.
        var rms: [Double] = []
        var peak = 0.0
        var i = 0
        while i < n {
            let end = min(i + windowFrames, n)
            var sum = 0.0
            for j in i..<end { sum += Double(samples[j]) * Double(samples[j]) }
            let r = (sum / Double(end - i)).squareRoot()
            rms.append(r)
            peak = max(peak, r)
            i = end
        }
        guard peak > 0 else { return [] }
        let gate = peak * 0.15  // speech = ≥15% of peak window energy.

        // Second pass: coalesce consecutive speech windows into intervals.
        var intervals: [WordAligner.Interval] = []
        var runStart: Int?
        for (w, r) in rms.enumerated() {
            if r >= gate {
                if runStart == nil { runStart = w }
            } else if let s = runStart {
                intervals.append(interval(s, w, windowFrames: windowFrames, sr: sr))
                runStart = nil
            }
        }
        if let s = runStart { intervals.append(interval(s, rms.count, windowFrames: windowFrames, sr: sr)) }
        return intervals
    }

    private func interval(_ startWindow: Int, _ endWindow: Int, windowFrames: Int, sr: Double) -> WordAligner.Interval {
        WordAligner.Interval(
            start: Double(startWindow * windowFrames) / sr,
            end: Double(endWindow * windowFrames) / sr
        )
    }

    /// Diarizer label whose turns overlap the owner intervals the most (the owner anchor).
    func bestOverlapLabel(diarization: Diarization, intervals: [WordAligner.Interval]) -> String? {
        guard !intervals.isEmpty else { return nil }
        var perLabel: [String: TimeInterval] = [:]
        for turn in diarization.turns {
            for iv in intervals {
                perLabel[turn.speaker, default: 0] += WordAligner.overlap(turn.start, turn.end, iv.start, iv.end)
            }
        }
        return perLabel.filter { $0.value > 0 }.max { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        }?.key
    }

    // MARK: - Audio prep

    /// Relative filename of the channel that feeds ASR + diarization in single-channel modes.
    /// For `.merged`, ASR runs on both channels and diarization runs on the system channel;
    /// callers that still want a single name use this and treat the system channel as primary.
    private func primaryAudioFile(_ session: Session) -> String {
        switch config.audioSource {
        case .system, .merged: return session.systemAudioFile
        case .mic:             return session.micAudioFile
        }
    }

    private struct ResampleReceipt: Codable {
        let source: String
        let output: String
        let frames: Int64
    }

    /// Produce (or reuse) the 16 kHz mono input for a session WAV. Resamples once into the
    /// session dir as `<name>-16k.wav` so re-runs reuse it.
    private func resampled(_ relativeName: String, in dir: URL, sessionID: String) throws -> URL {
        let source = dir.appendingPathComponent(relativeName)
        let outName = (relativeName as NSString).deletingPathExtension + "-16k.wav"
        let out = dir.appendingPathComponent(outName)
        let receiptURL = out.appendingPathExtension("json")
        let digest = try FileDigest.sha256(at: source)
        if let receipt = try? readJSON(ResampleReceipt.self, from: receiptURL),
           receipt.source == digest, let file = try? AVAudioFile(forReading: out),
           file.length == receipt.frames, file.processingFormat.sampleRate == 16000,
           file.processingFormat.channelCount == 1,
           try FileDigest.sha256(at: out) == receipt.output { return out }
        try AudioResampler.resample(input: source, output: out)
        let file = try AVAudioFile(forReading: out)
        let input = try AVAudioFile(forReading: source)
        let expected = Double(input.length) * 16000 / input.processingFormat.sampleRate
        guard abs(Double(file.length) - expected) <= 1,
              try FileDigest.sha256(at: source) == digest else { throw AudioResampler.ResampleError.conversionFailed }
        let receipt = try ResampleReceipt(source: digest, output: FileDigest.sha256(at: out), frames: file.length)
        try writeJSON(receipt, to: receiptURL)
        return out
    }

    // MARK: - Output location + series memory (M3.9)

    /// Per-session continuity context: the series subfolder (when a vault is set), the previous
    /// meeting's notes, the running `state.md`, and the assembled summariser prompt block.
    private struct SeriesContext: Sendable {
        var folderURL: URL?
        var priorNotes: String?
        var priorState: String?
        var promptBlock: String?
    }

    private func loadSeriesContext(for session: Session) throws -> SeriesContext {
        let inSeries = try store.list().filter { $0.seriesKey == session.seriesKey }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let earliest = inSeries.first ?? session
        let folder = config.vaultDirectory.map { vault in
            let previousFolder = inSeries.compactMap { $0.lastExport?.url.deletingLastPathComponent() }
                .first { $0.deletingLastPathComponent().standardizedFileURL.path == vault.standardizedFileURL.path }
            return previousFolder ?? vault.appendingPathComponent(
                MarkdownComposer.seriesFolder(title: earliest.event?.title ?? earliest.title, key: session.seriesKey),
                isDirectory: true)
        }
        let earlier = inSeries.reversed().filter { ($0.createdAt, $0.id) < (session.createdAt, session.id) }
        var previousNotes: String?
        var previousState: String?
        for prior in earlier {
            if let published = prior.publishedMeeting, published.seriesKey == session.seriesKey {
                if previousNotes == nil { previousNotes = published.notes }
                if previousState == nil { previousState = published.state }
            } else if previousNotes == nil, prior.completedStages.contains(.output) {
                let url = store.artifactURL(for: prior.id, named: "notes.md")
                if FileManager.default.fileExists(atPath: url.path) { previousNotes = try String(contentsOf: url, encoding: .utf8) }
            }
            if previousState != nil && previousNotes != nil { break }
        }
        return SeriesContext(folderURL: folder, priorNotes: previousNotes, priorState: previousState,
                             promptBlock: SummaryPrompt.seriesContextBlock(priorState: previousState, priorNotes: previousNotes))
    }

    private func publish(_ snapshot: Session.PublishedMeeting, for session: Session, folder: URL?) throws {
        func commit() throws {
            var updated = session
            updated.publishedMeeting = snapshot
            updated.completedStages.insert(.output)
            try store.write(updated)
        }
        guard let folder else { try commit(); return }
        // Serialize last-state selection and publication across app and CLI processes.
        let lockURL = folder.appendingPathComponent(".tatlin-series.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let meetings = try store.list()
        let stateURL = folder.appendingPathComponent("state.md")
        // A pre-upgrade state can belong to a newer meeting without a dated snapshot.
        let newerLegacy = meetings.contains {
            $0.seriesKey == session.seriesKey && $0.publishedMeeting == nil && $0.completedStages.contains(.output)
                && ($0.createdAt, $0.id) > (session.createdAt, session.id)
        }
        if newerLegacy && FileManager.default.fileExists(atPath: stateURL.path) { try commit(); return }
        let latest = meetings.filter {
            $0.id != session.id && $0.publishedMeeting?.seriesKey == session.seriesKey && $0.publishedMeeting?.state != nil
        }.max { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let state: String?
        if let latest, snapshot.state == nil || (latest.createdAt, latest.id) > (session.createdAt, session.id) {
            state = latest.publishedMeeting?.state
        } else {
            state = snapshot.state
        }
        if let state {
            try state.write(to: stateURL, atomically: true, encoding: .utf8)
        } else if session.publishedMeeting?.state != nil {
            if FileManager.default.fileExists(atPath: stateURL.path) { try FileManager.default.removeItem(at: stateURL) }
        }
        try commit()
    }

    private func exportNote(_ markdown: String, for session: Session, in directory: URL) throws -> Session.ExportReceipt {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let bytes = Data(markdown.utf8)
        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let hash = digest(bytes)
        let previous = session.lastExport
        let preferred = directory.appendingPathComponent(MarkdownComposer.exportFilename(for: session))
        var target = preferred
        if let previous, previous.url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path {
            target = previous.url
        }

        // Coordinate the digest check and replacement with other document writers.
        // Exclusive creation also protects files from uncoordinated concurrent creators.
        while true {
            var coordinationError: NSError?
            var outcome: Result<Bool, Error> = .success(false)
            NSFileCoordinator().coordinate(writingItemAt: target, options: [], error: &coordinationError) { url in
                outcome = Result {
                    if fm.fileExists(atPath: url.path) {
                        guard previous?.url.standardizedFileURL == url.standardizedFileURL,
                              let oldHash = previous?.sha256,
                              try digest(Data(contentsOf: url)) == oldHash else { return false }
                        if hash != oldHash { try bytes.write(to: url, options: .atomic) }
                    } else {
                        do { try bytes.write(to: url, options: .withoutOverwriting) }
                        catch let error as CocoaError where error.code == .fileWriteFileExists { return false }
                    }
                    return true
                }
            }
            if let coordinationError { throw coordinationError }
            if try outcome.get() { return Session.ExportReceipt(url: target, sha256: hash) }
            target = preferred.deletingPathExtension()
                .appendingPathExtension("recovered-\(UUID().uuidString).md")
        }
    }

    // MARK: - Stage gating + JSON I/O

    private func shouldRun(_ stage: PipelineStage, from: PipelineStage) -> Bool {
        order(stage) >= order(from)
    }

    private func order(_ stage: PipelineStage) -> Int {
        PipelineStage.allCases.firstIndex(of: stage) ?? 0
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    private func writeNotesMarkdown(_ notes: MeetingNotes, to url: URL) throws {
        try MarkdownComposer.notesBody(notes).write(to: url, atomically: true, encoding: .utf8)
    }
}
