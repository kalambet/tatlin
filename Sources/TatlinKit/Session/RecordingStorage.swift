import Foundation

public struct RecordingStorage: Sendable {
    public struct Row: Identifiable, Sendable {
        public let id: String
        public let title: String
        public let createdAt: Date
        public let directory: URL
        public let bytes: Int64
        public let removableBytes: Int64
    }

    public let store: SessionStore
    public init(store: SessionStore) { self.store = store }

    // One hour of two 48 kHz float32 mono channels plus room for resampled copies.
    public static let lowSpaceThreshold: Int64 = 2_000_000_000
    public static func isLowSpace(_ bytes: Int64?) -> Bool {
        bytes.map { $0 < lowSpaceThreshold } ?? false
    }

    public func availableBytes() throws -> Int64? {
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        return try store.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    private func audioFiles(_ session: Session, in dir: URL) throws -> [URL] {
        let captureParts = (session.captureParts ?? []).flatMap { [$0.system, $0.mic] }
        let names = ([session.micAudioFile, session.systemAudioFile, "raw-mic.wav", "raw-system.wav"]
            + captureParts + (session.retainedCaptureFiles ?? []))
            .filter { $0 == ($0 as NSString).lastPathComponent && $0.lowercased().hasSuffix(".wav") }
        var allowed = Set(names)
        for name in names {
            let resampled = (name as NSString).deletingPathExtension + "-16k.wav"
            allowed.formUnion([resampled, resampled + ".json"])
        }
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return try files.filter {
            guard allowed.contains($0.lastPathComponent) else { return false }
            let values = try $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
    }

    private func size(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileAllocatedSizeKey, .fileSizeKey])
        return Int64(values.fileAllocatedSize ?? values.fileSize ?? 0)
    }

    public func rows() throws -> [Row] {
        try store.list().map { session in
            let dir = store.directory(for: session.id)
            let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            let bytes = try files.reduce(Int64(0)) { try $0 + size($1) }
            let removable = session.completedStages.contains(.output) ? try audioFiles(session, in: dir).reduce(Int64(0)) { try $0 + size($1) } : 0
            return Row(id: session.id, title: session.title, createdAt: session.createdAt,
                       directory: dir, bytes: bytes, removableBytes: removable)
        }
    }

    public func removeAudio(id: String) throws {
        guard id == (id as NSString).lastPathComponent, id != ".", id != "..", !id.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        let dir = store.directory(for: id)
        guard dir.resolvingSymlinksInPath().standardizedFileURL.path == store.sessionsDir.resolvingSymlinksInPath().appendingPathComponent(id).standardizedFileURL.path,
              let lease = try CaptureLease(directory: dir) else { throw CaptureError.sessionInUse }
        defer { withExtendedLifetime(lease) {} }
        let session = try store.load(id: id)
        guard session.id == id, session.completedStages.contains(.output), session.captureStatus != .recording else { throw CaptureError.sessionInUse }
        for file in try audioFiles(session, in: dir) { try FileManager.default.removeItem(at: file) }
    }
}
