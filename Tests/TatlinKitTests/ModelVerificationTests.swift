import Foundation
import Testing
@testable import TatlinKit

@Test func offlineModelVerification() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ModelStore(root: root)
    let file = ModelFile(urlString: "", sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                         sizeBytes: 3, relativePath: "model")
    let spec = ModelSpec(key: "fixture", displayName: "Fixture", kind: .asr, files: [file], license: "MIT")
    #expect(throws: ModelVerificationError.self) { try store.verify(spec) }
    try FileManager.default.createDirectory(at: store.directory(for: spec), withIntermediateDirectories: true)
    let url = store.localURL(for: file, in: spec)
    try Data("abc".utf8).write(to: url)
    try await ModelDownloader(store: store).download(spec)
    #expect(store.isVerified(spec))
    try Data("abd".utf8).write(to: url, options: .atomic)
    #expect(!store.isVerified(spec))
    #expect(throws: ModelVerificationError.self) { try store.verify(spec) }
}

@Test func readinessRequiresTheProductionEngines() {
    let optional = "voxtral-mini-4b-realtime-2602"
    #expect(!ModelManifest.isReady(installedKeys: [optional]))
    #expect(!ModelManifest.isReady(installedKeys: [optional, ModelManifest.diarizer, ModelManifest.summarizer]))
    #expect(!ModelManifest.isReady(installedKeys: [ModelManifest.parakeet, ModelManifest.summarizer]))
    #expect(ModelManifest.isReady(installedKeys: [ModelManifest.parakeet, ModelManifest.diarizer, ModelManifest.summarizer]))
}
