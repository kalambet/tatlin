import Foundation

/// Persists the user's choice of vault folder as a **security-scoped bookmark**
/// so writes survive relaunch under the App Sandbox (ADR-9a).
///
/// `UserDefaults` keys:
/// - `vaultBookmark` (Data) — the canonical permission grant.
/// - `vaultPath` (String) — display only; mirrors the path the user picked.
///
/// Resolving a bookmark only restores the right to *ask* for access; the caller
/// still has to bracket I/O with `startAccessingSecurityScopedResource()` /
/// `stopAccessingSecurityScopedResource()`. See `AppModel.runPipeline`.
enum VaultBookmark {
    private static let bookmarkKey = "vaultBookmark"
    private static let displayKey = "vaultPath"

    static var displayPath: String {
        UserDefaults.standard.string(forKey: displayKey) ?? ""
    }

    static func save(_ url: URL, defaults: UserDefaults = .standard) throws {
        let data = try url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        defaults.set(data, forKey: bookmarkKey)
        defaults.set(url.path, forKey: displayKey)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
        UserDefaults.standard.removeObject(forKey: displayKey)
    }

    enum Access {
        case sessionOnly
        case unavailable(String)
        case granted(URL)

        var directory: URL? {
            if case .granted(let url) = self { return url }
            return nil
        }
    }

    /// The caller holds a granted scope through export and releases it afterwards.
    static func access(defaults: UserDefaults = .standard) -> Access {
        let path = defaults.string(forKey: displayKey) ?? ""
        guard let data = defaults.data(forKey: bookmarkKey) else {
            return path.isEmpty ? .sessionOnly : .unavailable(path)
        }
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            guard url.startAccessingSecurityScopedResource() else { return .unavailable(path) }
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue,
                  FileManager.default.isWritableFile(atPath: url.path) else {
                url.stopAccessingSecurityScopedResource()
                return .unavailable(path)
            }
            if stale { try? save(url, defaults: defaults) }
            return .granted(url)
        } catch { return .unavailable(path) }
    }
}
