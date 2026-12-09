import Foundation
import CryptoKit

public enum ModelVerificationError: LocalizedError {
    case unpinned(String), missing(String), changed(String), externallyManaged

    public var errorDescription: String? {
        switch self {
        case .unpinned(let name): return "Missing expected checksum for \(name)."
        case .missing(let name): return "Missing model file: \(name)."
        case .changed(let name): return "Model verification failed for \(name)."
        case .externallyManaged: return "This model is managed by FluidAudio."
        }
    }
}

/// Manages the on-disk layout for downloaded models (plan.md Q7, M1B.1):
///
/// ```
/// <root>/models/{asr,diarization,llm}/<key>/
///     <relativePath for each ModelFile>
/// ```
///
/// All path arithmetic is in this struct so every other component stays consistent.
/// No FileManager I/O happens at init; access is lazy and non-throwing for path helpers.
public struct ModelStore: Sendable {
    /// Root passed from `SessionStore.root` or injected in tests.
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Convenience: create a `ModelStore` rooted at the same Application Support root
    /// as a `SessionStore`.
    public init(sessionStoreRoot: URL) {
        self.root = sessionStoreRoot
    }

    // MARK: - Path helpers

    /// `<root>/models`
    public var modelsDir: URL {
        root.appendingPathComponent("models", isDirectory: true)
    }

    /// `<root>/models/{asr|diarization|llm}`
    public func kindDir(for kind: ModelKind) -> URL {
        modelsDir.appendingPathComponent(kind.rawValue, isDirectory: true)
    }

    /// `<root>/models/<kind>/<key>/`
    public func directory(for spec: ModelSpec) -> URL {
        let folder = spec.key == ModelManifest.diarizer ? "speaker-diarization" : spec.key
        return kindDir(for: spec.kind).appendingPathComponent(folder, isDirectory: true)
    }

    /// Absolute URL for one file within a model's local directory.
    public func localURL(for file: ModelFile, in spec: ModelSpec) -> URL {
        directory(for: spec).appendingPathComponent(file.relativePath, isDirectory: false)
    }

    private struct VerifiedFile: Codable, Equatable {
        let expected: String
        let size: Int64
        let modified: Date
        let inode: UInt64
    }

    private func stamp(_ file: ModelFile, in spec: ModelSpec) throws -> VerifiedFile {
        guard let expected = file.sha256 else { throw ModelVerificationError.unpinned(file.relativePath) }
        let url = localURL(for: file, in: spec)
        guard FileManager.default.fileExists(atPath: url.path) else { throw ModelVerificationError.missing(file.relativePath) }
        // Resolve symlinks so a verified legacy installation observes changes to the target.
        let attrs = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, let inode = attrs[.systemFileNumber] as? NSNumber,
              let modified = attrs[.modificationDate] as? Date,
              file.sizeBytes == nil || file.sizeBytes == size.int64Value else {
            throw ModelVerificationError.changed(file.relativePath)
        }
        return VerifiedFile(expected: expected, size: size.int64Value, modified: modified, inode: inode.uint64Value)
    }

    private func receipt(_ spec: ModelSpec) -> URL {
        directory(for: spec).appendingPathComponent(".tatlin-verified.json")
    }

    /// Always hash bytes when explicitly verifying, including installations predating receipts.
    public func verify(_ spec: ModelSpec) throws {
        guard !spec.files.isEmpty else { throw ModelVerificationError.externallyManaged }
        var verified = [String: VerifiedFile]()
        for file in spec.files {
            let before = try stamp(file, in: spec)
            guard try digest(at: localURL(for: file, in: spec)) == before.expected,
                  try stamp(file, in: spec) == before else { throw ModelVerificationError.changed(file.relativePath) }
            verified[file.relativePath] = before
        }
        try JSONEncoder().encode(verified).write(to: receipt(spec), options: .atomic)
    }

    /// Cheap readiness query for files previously verified against this manifest.
    public func isVerified(_ spec: ModelSpec) -> Bool {
        guard !spec.files.isEmpty, let data = try? Data(contentsOf: receipt(spec)),
              let entries = try? JSONDecoder().decode([String: VerifiedFile].self, from: data) else { return false }
        return spec.files.allSatisfy { file in
            guard let current = try? stamp(file, in: spec) else { return false }
            return entries[file.relativePath] == current
        }
    }

    func digest(at url: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw DownloadError.filesystemError(underlying: error)
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            throw DownloadError.filesystemError(underlying: error)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Presence checks

    /// True when all files for `spec` are present on disk (not necessarily verified).
    public func isPresent(_ spec: ModelSpec) -> Bool {
        spec.files.allSatisfy { file in
            FileManager.default.fileExists(
                atPath: localURL(for: file, in: spec).path
            )
        }
    }

    /// Returns which files of `spec` are missing from disk.
    public func missingFiles(in spec: ModelSpec) -> [ModelFile] {
        spec.files.filter { file in
            !FileManager.default.fileExists(
                atPath: localURL(for: file, in: spec).path
            )
        }
    }

    // MARK: - Listing

    /// All specs from `catalogue` that have every file present on disk.
    public func installed(from catalogue: [ModelSpec] = ModelManifest.default) -> [ModelSpec] {
        catalogue.filter { isPresent($0) }
    }

    /// All specs from `catalogue` that are not yet fully downloaded.
    public func available(from catalogue: [ModelSpec] = ModelManifest.default) -> [ModelSpec] {
        catalogue.filter { !isPresent($0) }
    }
}
