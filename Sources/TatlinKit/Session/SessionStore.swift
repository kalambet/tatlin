import Foundation

/// Owns the on-disk session layout under Application Support (plan.md Q7):
///
/// ```
/// <root>/sessions/<id>/
///     session.json
///     raw-system.wav, raw-mic.wav
///     transcript.json, diarization.json, aligned.json, notes.md
/// ```
///
/// All artifact reads/writes go through here so stages stay re-runnable and crash-safe.
public struct SessionStore: Sendable {
    /// Root directory (defaults to `~/Library/Application Support/<bundleID>`).
    public let root: URL

    public init(root: URL? = nil) throws {
        if let root {
            self.root = root
        } else {
            let appSupport = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true
            )
            self.root = appSupport.appendingPathComponent(Tatlin.bundleIdentifier, isDirectory: true)
        }
    }

    /// `<root>/sessions`
    public var sessionsDir: URL { root.appendingPathComponent("sessions", isDirectory: true) }

    /// Directory for a given session id.
    public func directory(for id: String) -> URL {
        sessionsDir.appendingPathComponent(id, isDirectory: true)
    }

    /// Create the session directory and persist the initial `session.json`.
    /// Call this the instant the user clicks Start, before audio flows.
    public func create(_ session: Session) throws -> URL {
        let dir = directory(for: session.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try write(session)
        return dir
    }

    /// Absolute URL for a session artifact (e.g. the system/mic WAVs).
    public func artifactURL(for id: String, named filename: String) -> URL {
        directory(for: id).appendingPathComponent(filename, isDirectory: false)
    }

    // MARK: - session.json

    private func sessionJSONURL(for id: String) -> URL {
        directory(for: id).appendingPathComponent("session.json", isDirectory: false)
    }

    public func write(_ session: Session) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(session)
        try data.write(to: sessionJSONURL(for: session.id), options: .atomic)
    }

    public func load(id: String) throws -> Session {
        let data = try Data(contentsOf: sessionJSONURL(for: id))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Session.self, from: data)
    }

    /// All sessions on disk, newest first.
    public func list() throws -> [Session] {
        guard FileManager.default.fileExists(atPath: sessionsDir.path) else { return [] }
        let ids = try FileManager.default.contentsOfDirectory(atPath: sessionsDir.path)
        return ids.compactMap { try? load(id: $0) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Mark a stage complete and persist.
    public func markCompleted(_ stage: PipelineStage, for id: String) throws {
        var session = try load(id: id)
        session.completedStages.insert(stage)
        try write(session)
    }

    func finishCapture(id: String, interrupted: Bool) throws -> Bool {
        var session = try load(id: id)
        if var parts = session.captureParts, var part = parts.popLast() {
            let system = try recoverTrack(part.system, for: &session)
            let mic = try recoverTrack(part.mic, for: &session)
            let hasContinuation = system != nil || mic != nil
            if hasContinuation {
                part.system = system ?? part.system
                part.mic = mic ?? part.mic
                parts.append(part)
                // The original audio is still readable. New audio makes all previous
                // processing checkpoints stale, even before the joined files are published.
                session.completedStages = [.capture]
                session.processingCheckpoints = nil
            } else {
                session.retainedCaptureFiles = (session.retainedCaptureFiles ?? []) + [part.system, part.mic]
            }
            session.captureParts = parts.isEmpty ? nil : parts
            session.completedStages.insert(.capture)
            session.captureStatus = interrupted ? .interrupted : .finished
            if hasContinuation { session.endedAt = interrupted ? nil : Date() }
            try write(session)
            return true
        }
        let system = try recoverTrack(session.systemAudioFile, for: &session)
        let mic = try recoverTrack(session.micAudioFile, for: &session)
        let usable = system != nil || mic != nil
        if let system { session.systemAudioFile = system }
        if let mic { session.micAudioFile = mic }
        session.captureStatus = usable ? (interrupted ? .interrupted : .finished) : .empty
        if usable { session.completedStages.insert(.capture) } else { session.completedStages.remove(.capture) }
        if !interrupted, session.endedAt == nil { session.endedAt = Date() }
        try write(session)
        return usable
    }

    private func recoverTrack(_ name: String, for session: inout Session) throws -> String? {
        let path = artifactURL(for: session.id, named: name)
        guard let recovered = try CaptureRecovery.recover(path)?.lastPathComponent else { return nil }
        if recovered != name {
            session.retainedCaptureFiles = (session.retainedCaptureFiles ?? []) + [name]
        }
        return recovered
    }

    /// Call with the session lease held, before the recorder opens either writer.
    func beginContinuation(_ session: Session) throws -> Session.CapturePart {
        guard session.canResumeRecording else { throw CaptureError.sessionInUse }
        let id = UUID()
        let part = Session.CapturePart(id: id, system: "part-\(id)-system.wav", mic: "part-\(id)-mic.wav")
        var active = session
        active.captureParts = (active.captureParts ?? []) + [part]
        active.captureStatus = .recording
        active.completedStages.remove(.capture)
        try write(active)
        return part
    }

    public func resumable() throws -> [Session] {
        var result: [Session] = []
        for candidate in try list() {
            guard !candidate.completedStages.contains(.output), candidate.captureStatus != .empty,
                  let lease = try CaptureLease(directory: directory(for: candidate.id)) else { continue }
            defer { withExtendedLifetime(lease) {} }
            let session = try load(id: candidate.id)
            guard !session.completedStages.contains(.output), session.captureStatus != .empty else { continue }
            if session.completedStages.contains(.capture), session.captureStatus != nil {
                result.append(session)
                continue
            }
            let usable = try finishCapture(id: session.id, interrupted: !session.completedStages.contains(.capture))
            if usable { result.append(try load(id: session.id)) }
        }
        return result
    }
}
