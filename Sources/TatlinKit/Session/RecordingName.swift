import Foundation
import CryptoKit

/// Kept separate from session.json while the recorder or pipeline owns that file.
public struct RecordingName: Codable, Sendable {
    public enum State: Codable, Sendable {
        case lookingUp
        case chooseEvent([EventSnapshot], unavailable: [String])
        case optionalName(unavailable: [String])
        case decided(title: String, event: EventSnapshot?)

        public var needsInput: Bool {
            switch self {
            case .chooseEvent, .optionalName: true
            case .lookingUp, .decided: false
            }
        }

        public var waitsForCalendar: Bool {
            switch self {
            case .lookingUp, .chooseEvent: true
            case .optionalName, .decided: false
            }
        }
    }

    public let token: UUID
    public var state: State

    public init(token: UUID = UUID(), state: State) {
        self.token = token
        self.state = state
    }
}

extension SessionStore {
    private func nameURL(_ id: String) -> URL {
        artifactURL(for: id, named: "recording-name.json")
    }

    public func recordingName(for id: String) throws -> RecordingName? {
        let url = nameURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(RecordingName.self, from: Data(contentsOf: url))
    }

    public func saveRecordingName(_ name: RecordingName, for id: String) throws {
        try JSONEncoder().encode(name).write(to: nameURL(id), options: .atomic)
    }

    func clearRecordingName(for id: String) throws {
        let url = nameURL(id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Called only with the session lease, before the pipeline loads its snapshot.
    func applyRecordingName(to session: Session) throws -> Session {
        guard let name = try recordingName(for: session.id) else { return session }
        if name.state.waitsForCalendar { throw RecordingNameError.awaitingCalendar }
        guard case .decided(let title, let event) = name.state, session.lastExport == nil else { return session }
        var updated = session
        updated.title = title
        updated.event = event
        try write(updated)
        // The app may have submitted a new sidecar while the pipeline acquired its lease.
        // Keep the sidecar until the app reconciles it after processing.
        return updated
    }

    public struct RenamedExport: Sendable {
        public let previousURL: URL
        public let url: URL
    }

    /// Reconcile after recording/processing, under the same lease as the pipeline.
    @discardableResult
    public func settleRecordingName(for id: String) throws -> RenamedExport? {
        guard let name = try recordingName(for: id),
              case .decided(let title, let event) = name.state else { return nil }
        guard let lease = try CaptureLease(directory: directory(for: id)) else { throw CaptureError.sessionInUse }
        defer { withExtendedLifetime(lease) {} }
        var session = try load(id: id)
        guard let previous = session.lastExport else {
            session.title = title
            session.event = event
            try write(session)
            try clearRecordingName(for: id)
            return nil
        }
        if session.title == title, session.pendingExportRename == nil {
            try clearRecordingName(for: id)
            return nil
        }
        var renamed = session
        renamed.title = title
        let target = previous.url.deletingLastPathComponent()
            .appendingPathComponent(MarkdownComposer.exportFilename(for: renamed))
        let expected = try session.pendingExportRename ?? makeRename(title: title, session: session,
                                                                    previous: previous, target: target)
        session.pendingExportRename = expected
        try write(session)

        try coordinateRename(from: previous.url, to: expected.receipt.url) { source, destination in
            let fm = FileManager.default
            let moved = source != destination
            if moved, fm.fileExists(atPath: source.path) {
                guard !fm.fileExists(atPath: destination.path),
                      try FileDigest.sha256(at: source) == previous.sha256 else {
                    throw RecordingNameError.protectedExport
                }
                try fm.moveItem(at: source, to: destination)
            }
            guard fm.fileExists(atPath: destination.path) else { throw RecordingNameError.protectedExport }
            let data = try Data(contentsOf: destination)
            let hash = Self.digest(data)
            if hash != expected.receipt.sha256 {
                guard hash == previous.sha256 else { throw RecordingNameError.protectedExport }
                let updated = try MarkdownComposer.retitle(data, from: session.title, to: expected.title)
                guard Self.digest(updated) == expected.receipt.sha256 else { throw RecordingNameError.protectedExport }
                try updated.write(to: destination, options: .atomic)
            }
        }
        session.title = expected.title
        session.titleIndependentSeriesKey = session.publishedMeeting?.seriesKey ?? session.seriesKey
        session.lastExport = expected.receipt
        session.pendingExportRename = nil
        try write(session)
        try clearRecordingName(for: id)
        return RenamedExport(previousURL: previous.url, url: expected.receipt.url)
    }

    private func makeRename(title: String, session: Session, previous: Session.ExportReceipt,
                            target: URL) throws -> Session.ExportRename {
        let data = try Data(contentsOf: previous.url)
        guard Self.digest(data) == previous.sha256 else { throw RecordingNameError.protectedExport }
        let updated = try MarkdownComposer.retitle(data, from: session.title, to: title)
        return Session.ExportRename(title: title, receipt: .init(url: target, sha256: Self.digest(updated)))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func coordinateRename(from source: URL, to destination: URL,
                                  work: (URL, URL) throws -> Void) throws {
        var error: NSError?
        var result: Result<Void, Error> = .success(())
        let coordinator = NSFileCoordinator()
        if source == destination {
            coordinator.coordinate(writingItemAt: source, options: [], error: &error) { url in
                result = Result { try work(url, url) }
            }
        } else {
            coordinator.coordinate(writingItemAt: source, options: .forMoving,
                                   writingItemAt: destination, options: [], error: &error) { old, new in
                result = Result { try work(old, new) }
            }
        }
        if let error { throw error }
        try result.get()
    }
}

public enum RecordingNameError: LocalizedError {
    case awaitingCalendar
    case protectedExport

    public var errorDescription: String? {
        switch self {
        case .awaitingCalendar: "Choose a meeting before generating notes."
        case .protectedExport: "The exported note has changed or its new filename is occupied."
        }
    }
}
