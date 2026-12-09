import AppKit
import SwiftUI
import TatlinKit

struct RecordingStorageView: View {
    @State private var rows: [RecordingStorage.Row] = []
    @State private var free: Int64?
    @State private var selected: RecordingStorage.Row?
    @State private var error: String?
    private func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Sessions use " + bytes(rows.reduce(0) { $0 + $1.bytes }))
                Spacer()
                Button("Refresh", action: refresh)
            }
            if let free {
                Text(bytes(free) + " available")
                    .foregroundStyle(RecordingStorage.isLowSpace(free) ? Color.orange : Color.secondary)
            }
            if let error { Text(error).foregroundStyle(.red) }
            List(rows) { row in
                HStack {
                    VStack(alignment: .leading) {
                        Text(row.title)
                        Text(row.id + " · " + bytes(row.bytes)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([row.directory]) }
                    if row.removableBytes > 0 { Button("Remove audio…") { selected = row } }
                }
            }
        }
        .onAppear(perform: refresh)
        .alert("Remove this meeting’s audio?", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }), presenting: selected) { row in
            Button("Remove audio", role: .destructive) {
                do { try RecordingStorage(store: SessionStore()).removeAudio(id: row.id); refresh() }
                catch { self.error = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text("Remove " + bytes(row.removableBytes) + " of original and resampled audio for " + row.title + "? Reprocessing will require a backup. Notes and transcripts are kept.")
        }
    }

    private func refresh() {
        do {
            let storage = try RecordingStorage(store: SessionStore())
            rows = try storage.rows()
            free = try storage.availableBytes()
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
