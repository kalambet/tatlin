import Foundation

/// The pipeline stages, in order. A session records which have completed so any stage
/// is independently re-runnable against the saved audio (plan.md crash-safety, Q7).
public enum PipelineStage: String, Codable, CaseIterable, Sendable {
    case capture
    case transcription
    case diarization
    case alignment
    case speakerID
    case summarization
    case output
}

/// On-disk session record (`session.json`). Created the instant the user clicks Start,
/// before audio flows, so the directory and metadata survive a crash.
public struct Session: Codable, Sendable {
    /// Sortable identifier, also the directory name, e.g. "2026-06-18T143000Z".
    public var id: String
    public var createdAt: Date
    public enum CaptureStatus: String, Codable, Sendable { case recording, interrupted, finished, empty }
    public var captureStatus: CaptureStatus?
    public var endedAt: Date?
    /// Resolved display name: calendar event title when matched, else a timestamped default.
    public var title: String
    /// Calendar metadata when an event was matched at Start (plan.md ADR-13).
    public var event: EventSnapshot?
    /// Relative filenames within the session directory.
    public var systemAudioFile: String
    public var micAudioFile: String

    struct CapturePart: Codable, Sendable {
        let id: UUID
        var system: String
        var mic: String
    }

    /// Continuations remain separate until the pipeline can join and commit both tracks.
    var captureParts: [CapturePart]?
    var retainedCaptureFiles: [String]?

    public var canResumeRecording: Bool {
        captureStatus == .interrupted && completedStages.contains(.capture)
            && !completedStages.contains(.output) && lastExport == nil
    }

    public struct ExportReceipt: Codable, Sendable {
        public let url: URL
        public let sha256: String
    }

    struct PublishedMeeting: Codable, Sendable {
        let seriesKey: String
        let notes: String
        let state: String?
    }
    var publishedMeeting: PublishedMeeting?
    public var lastExport: ExportReceipt?
    struct ExportRename: Codable, Sendable {
        let title: String
        let receipt: ExportReceipt
    }
    var pendingExportRename: ExportRename?
    var titleIndependentSeriesKey: String?
    struct ProcessingCheckpoint: Codable, Equatable, Sendable {
        let inputs: [String]
        let artifacts: [String: String]
    }

    var processingCheckpoints: [String: ProcessingCheckpoint]?
    public var completedStages: Set<PipelineStage>

    public init(
        id: String,
        createdAt: Date,
        endedAt: Date? = nil,
        title: String,
        event: EventSnapshot? = nil,
        systemAudioFile: String = "raw-system.wav",
        micAudioFile: String = "raw-mic.wav",
        completedStages: Set<PipelineStage> = []
    ) {
        self.id = id
        self.createdAt = createdAt
        self.endedAt = endedAt
        self.title = title
        self.event = event
        self.systemAudioFile = systemAudioFile
        self.micAudioFile = micAudioFile
        self.completedStages = completedStages
    }
}

public extension Session {
    /// Default timestamped title when no calendar event matches (plan.md ADR-13).
    static func defaultTitle(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HHmm"
        return "Tatlin \(f.string(from: date))"
    }

    /// Sortable session id from a date, e.g. "2026-06-18T143000Z" (UTC, filename-safe).
    static func makeID(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HHmmss'Z'"
        return f.string(from: date)
    }

    /// Stable key grouping recurring meetings into a series (plan.md M3.9 / ADR-14): the
    /// calendar recurring-event identity when present, else the normalized title. Prefixed so
    /// an id and a title can never collide.
    var seriesKey: String {
        if let titleIndependentSeriesKey { return titleIndependentSeriesKey }
        if let id = event?.seriesID { return "id:\(id)" }
        return "title:\(Self.normalizedTitle(title))"
    }

    /// Normalized title for title-based series grouping: lowercased, whitespace-collapsed.
    /// Timestamped default titles stay unique (so ad-hoc meetings don't group spuriously).
    static func normalizedTitle(_ title: String) -> String {
        title.lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
            .joined(separator: " ")
    }
}
