import AppKit
import SwiftUI
import TatlinKit

struct MenuContentView: View {
    let model: AppModel
    @Environment(ModelCatalog.self) private var catalog

    @AppStorage("settingsPane") private var settingsPane: SettingsPane = .general
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Label(model.menuStatusText, systemImage: statusSymbol)

        if model.isProcessing {
            Label(processingText, systemImage: "hourglass")
        }

        Divider()

        // Recording on/off as a native checkmark item: ✓ while recording, unchecked when idle.
        // The custom binding routes the click through `AppModel.toggle()` (which owns the
        // start/stop side effects) and reflects live state via `isRecording`.
        Toggle(isOn: Binding(get: { model.isRecording },
                             set: { _ in model.toggle() })) {
            Label("Recording", systemImage: "record.circle")
        }
        .disabled(model.capture == .stopping || model.isStarting || (!catalog.isReady && !model.isRecording))   // recording stays available even while a prior session processes
        .keyboardShortcut("r")

        if model.isRecording, model.captureStatus == .quiet {
            Button("Keep Recording") { model.keepRecording() }
        }

        if !catalog.isReady {
            Label("Model downloads required", systemImage: "exclamationmark.triangle.fill")
            Button("Open Models…") {
                settingsPane = .models
                openSettings()
            }
        }

        if let notice = model.exportNotice {
            Text(notice)
            Button("Open Vault Settings…") {
                settingsPane = .general
                openSettings()
            }
        }
        if let url = model.lastOutput {
            Button("Show last notes in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }

            Button {
                openInObsidian(url)
            } label: {
                Label("Open last notes", systemImage: "doc.text")
            }
        }

        if !model.pendingNames.isEmpty {
            Menu("Name Recordings") {
                ForEach(model.pendingNames) { prompt in
                    Button(prompt.date.formatted(date: .abbreviated, time: .shortened)) {
                        model.presentName(for: prompt.sessionID)
                    }
                }
            }
        }

        if let notice = model.namingNotice {
            Text(notice)
            Button("Retry Title Updates") { model.retryPendingRenames() }
        }

        if model.lastSessionID != nil {
            Button {
                model.presentSpeakerNaming()
            } label: {
                Label("Name speakers…", systemImage: "person.crop.circle.badge.questionmark")
            }
        }

        if !model.resumableSessions.isEmpty {
            Menu {
                ForEach(model.resumableSessions.prefix(5), id: \.id) { session in
                    Button {
                        model.resume(session.id)
                    } label: {
                        Text("\(session.title) — \(Self.relativeDate(session.createdAt))")
                    }
                }
            } label: {
                Label("Resume", systemImage: "arrow.clockwise")
            }
            .disabled(model.isRecording || !catalog.isReady)
        }

        Divider()

        SettingsLink {
            Label("Settings…", systemImage: "gearshape")
        }
        .keyboardShortcut(",")

        Button {
            NSApplication.shared.terminate(nil)
        } label: {
            Label("Quit Tatlin", systemImage: "power")
        }
        .keyboardShortcut("q")
    }

    private var statusSymbol: String {
        switch model.capture {
        case .starting: return "record.circle"
        case .recording: return "record.circle.fill"
        case .stopping: return "stop.circle"
        case .idle: break
        }
        switch model.lastResult {
        case .none: return "circle"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    /// Background-pipeline line, shown only while `model.isProcessing`.
    private var processingText: String {
        let message = model.processingMessage.map { "Processing: \($0)" } ?? "Processing…"
        let queued = model.processing.count - 1
        return queued > 0 ? "\(message)  (+\(queued) queued)" : message
    }

    private static func relativeDate(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: date, relativeTo: Date())
    }

    /// Open a note in Obsidian via its URL scheme; fall back to the default app handler if
    /// Obsidian isn't installed/registered. `obsidian://open?path=<abs>` lets Obsidian
    /// resolve the containing vault on its own — no vault-name configuration needed.
    private func openInObsidian(_ url: URL) {
        var components = URLComponents()
        components.scheme = "obsidian"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: url.path)]

        if let deepLink = components.url,
           NSWorkspace.shared.urlForApplication(toOpen: deepLink) != nil {
            NSWorkspace.shared.open(deepLink)
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}
