import Foundation
import AVFoundation
import Testing
@testable import TatlinKit

@Suite("SessionStore")
struct SessionStoreTests {
    private func tempStore() throws -> SessionStore {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tatlin-tests-\(UUID().uuidString)", isDirectory: true)
        return try SessionStore(root: dir)
    }

    @Test("create persists and reloads a session")
    func createRoundTrip() throws {
        let store = try tempStore()
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let session = Session(id: Session.makeID(for: date), createdAt: date, title: "Standup")
        _ = try store.create(session)

        let loaded = try store.load(id: session.id)
        #expect(loaded.id == session.id)
        #expect(loaded.title == "Standup")
        #expect(loaded.completedStages.isEmpty)
    }

    @Test("markCompleted advances stage status")
    func markCompleted() throws {
        let store = try tempStore()
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let session = Session(id: Session.makeID(for: date), createdAt: date, title: "Sync")
        _ = try store.create(session)

        try store.markCompleted(.capture, for: session.id)
        #expect(try store.load(id: session.id).completedStages.contains(.capture))
    }

    @Test("resumable = captured but not finished")
    func resumable() throws {
        let store = try tempStore()
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let session = Session(id: Session.makeID(for: date), createdAt: date, title: "Review")
        _ = try store.create(session)
        let url = store.artifactURL(for: session.id, named: session.systemAudioFile)
        let writer = AudioFileWriter(url: url)
        try writer.open()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        pcm.frameLength = 1024
        try writer.append(pcm)
        writer.close()

        // Recreate the stale length fields observed after killing an AVAudioFile writer.
        var data = try Data(contentsOf: url)
        let header = try #require(data.range(of: Data("data".utf8)))
        data.replaceSubrange(header.upperBound..<header.upperBound + 4, with: [0, 0, 0, 0])
        try data.write(to: url)
        do {
            let lease = try #require(try CaptureLease(directory: store.directory(for: session.id)))
            let active = try withExtendedLifetime(lease) { try store.resumable() }
            #expect(active.isEmpty)
        }
        let recovered = try #require(try store.resumable().first)
        #expect(recovered.captureStatus == .interrupted)
        #expect(recovered.systemAudioFile != session.systemAudioFile)
        #expect(try Data(contentsOf: url) == data)
        let repaired = try AVAudioFile(forReading: store.artifactURL(for: session.id, named: recovered.systemAudioFile))
        #expect(repaired.length == 1024)
        #expect(try store.resumable().count == 1)
        try store.markCompleted(.output, for: session.id)
        #expect(try store.resumable().isEmpty)
    }

    @Test("empty legacy capture never becomes a successful recording")
    func emptyCapture() throws {
        let store = try tempStore()
        let session = Session(id: "empty", createdAt: Date(), title: "Empty")
        _ = try store.create(session)
        let writer = AudioFileWriter(url: store.artifactURL(for: session.id, named: session.micAudioFile))
        try writer.open()
        writer.close()
        try store.markCompleted(.capture, for: session.id)
        #expect(try store.resumable().isEmpty)
        #expect(try store.load(id: session.id).captureStatus == .empty)
    }

    @Test("default title and id formatting")
    func formatting() {
        let date = Date(timeIntervalSince1970: 1_780_000_000) // 2026-05-28T...Z
        #expect(Session.defaultTitle(for: date).hasPrefix("Tatlin "))
        #expect(Session.makeID(for: date).contains("T"))
        #expect(Session.makeID(for: date).hasSuffix("Z"))
    }
}

@Test func recordingCleanupIsLimitedToCompletedSessionAudio() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try SessionStore(root: root)
    let storage = RecordingStorage(store: store)
    #expect(RecordingStorage.isLowSpace(1000))
    #expect(!RecordingStorage.isLowSpace(3_000_000_000))
    let pending = Session(id: "test", createdAt: Date(), title: "Test", completedStages: [.capture])
    let dir = try store.create(pending)
    let raw = dir.appendingPathComponent("raw-mic.wav")
    let notes = dir.appendingPathComponent("notes.md")
    let external = root.appendingPathComponent("vault.md")
    let model = root.appendingPathComponent("model")
    for url in [raw, notes, external, model] { try Data(repeating: 1, count: 8192).write(to: url) }
    let link = dir.appendingPathComponent("raw-system.wav")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
    #expect(throws: CaptureError.self) { try storage.removeAudio(id: pending.id) }
    try store.markCompleted(.output, for: pending.id)
    #expect(try storage.rows().first!.removableBytes > 0)
    do {
        let candidate = try CaptureLease(directory: dir)
        let lease = try #require(candidate)
        withExtendedLifetime(lease) {
            #expect(throws: CaptureError.self) { try storage.removeAudio(id: pending.id) }
        }
    }
    try storage.removeAudio(id: pending.id)
    #expect(!FileManager.default.fileExists(atPath: raw.path))
    for url in [notes, external, model, link] { #expect(FileManager.default.fileExists(atPath: url.path)) }
    #expect(try storage.rows().first!.removableBytes == 0)
}
