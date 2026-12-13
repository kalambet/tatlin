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
                if RecordingStorage.isLowSpace(free) {
                    Label("Low disk space · \(bytes(free)) available", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else {
                    Text("\(bytes(free)) available")
                        .foregroundStyle(.secondary)
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if rows.isEmpty && error == nil {
                ContentUnavailableView("No Recordings", systemImage: "waveform",
                                       description: Text("Record a meeting to see its storage here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !rows.isEmpty {
                List(rows) { row in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(row.title)
                            Text("\(row.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(bytes(row.bytes))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([row.directory]) }
                            .accessibilityLabel("Show \(row.title) in Finder")
                        if row.removableBytes > 0 {
                            Button("Remove Audio…") { selected = row }
                                .accessibilityLabel("Remove audio for \(row.title)")
                        }
                    }
                }
            } else {
                Spacer()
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
