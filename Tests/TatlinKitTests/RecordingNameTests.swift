import Foundation
import Testing
@testable import TatlinKit

struct RecordingNameTests {
    @Test func optionalAndConflictStatesPersistIndependently() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SessionStore(root: root)
        let a = Session(id: "a", createdAt: Date(), title: "Timestamp A")
        let b = Session(id: "b", createdAt: Date(), title: "Timestamp B")
        _ = try store.create(a)
        _ = try store.create(b)
        let conflict = RecordingName(state: .chooseEvent([EventSnapshot(title: "A"), EventSnapshot(title: "B")], unavailable: []))
        try store.saveRecordingName(conflict, for: a.id)
        try store.saveRecordingName(RecordingName(state: .optionalName(unavailable: ["macOS Calendar"])), for: b.id)
        #expect(try store.recordingName(for: a.id)?.token == conflict.token)
        #expect(throws: RecordingNameError.awaitingCalendar) { try store.applyRecordingName(to: a) }
        #expect(try store.applyRecordingName(to: b).title == "Timestamp B")
        try store.saveRecordingName(RecordingName(state: .decided(title: "Chosen Name", event: nil)), for: b.id)
        #expect(try store.applyRecordingName(to: b).title == "Chosen Name")
        #expect(try store.recordingName(for: a.id)?.state.waitsForCalendar == true)
    }

    @Test(arguments: [false, true])
    func lateTitlePreservesNoteContentAndUserEdits(edited: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SessionStore(root: root)
        var session = Session(id: "late", createdAt: Date(), title: "Timestamp", completedStages: [.output])
        let folder = try store.create(session)
        let original = folder.appendingPathComponent("Timestamp - late.md")
        let contents = "---\ntitle: Timestamp\nsource: Tatlin\n---\n\n# Timestamp\n\nBody and transcript\n"
        try Data(contents.utf8).write(to: original)
        session.lastExport = .init(url: original, sha256: try FileDigest.sha256(at: original))
        session.publishedMeeting = .init(seriesKey: session.seriesKey, notes: "Body", state: nil)
        try store.write(session)
        try store.saveRecordingName(RecordingName(state: .decided(title: "Design: Review", event: nil)), for: session.id)
        if edited {
            try "User draft".write(to: original, atomically: true, encoding: .utf8)
            #expect(throws: RecordingNameError.protectedExport) { try store.settleRecordingName(for: session.id) }
            #expect(try String(contentsOf: original, encoding: .utf8) == "User draft")
            return
        }
        let renamed = try store.settleRecordingName(for: session.id)
        let result = try #require(renamed)
        #expect(result.url.lastPathComponent == "Design Review - late.md")
        #expect(!FileManager.default.fileExists(atPath: original.path))
        let updated = try store.load(id: session.id)
        #expect(updated.seriesKey == session.seriesKey)
        #expect(updated.lastExport?.sha256 == (try FileDigest.sha256(at: result.url)))
        #expect(try String(contentsOf: result.url, encoding: .utf8) ==
                "---\ntitle: \"Design: Review\"\nsource: Tatlin\n---\n\n# Design: Review\n\nBody and transcript\n")
        #expect(try store.settleRecordingName(for: session.id) == nil)
    }
}
