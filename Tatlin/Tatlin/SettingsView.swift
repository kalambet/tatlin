import AppKit
import SwiftUI
import TatlinKit

private let calendarSkipListPlaceholder = """
Out of Office
OOO
Focus Time
Focus
Busy
"""

enum SettingsPane: String {
    case general, models, storage, about
}

/// Settings window (M3.6): vault path, audio source, output language, owner name, models.
/// Persisted to `UserDefaults` via `@AppStorage`; read back by `AppSettings.current()`.
struct SettingsView: View {
    let model: AppModel
    @AppStorage("settingsPane") private var pane: SettingsPane = .general
    @AppStorage("vaultPath") private var vaultPath = ""
    @AppStorage("audioSource") private var audioSource = "merged"
    @AppStorage("outputLanguage") private var outputLanguage = "match"
    @AppStorage("spokenLanguage") private var spokenLanguage = "auto"
    @AppStorage("ownerName") private var ownerName = "You"
    @AppStorage("calendarSkipList") private var calendarSkipListRaw = ""
    @AppStorage("onboardingComplete") private var onboardingComplete = false

    @Environment(ModelCatalog.self) private var catalog
    @Environment(\.openWindow) private var openWindow
    @State private var bookmarkError: String?
    @State private var pendingRemoval: ModelCatalog.Row?
    @State private var loginItem = LoginItem()

    var body: some View {
        TabView(selection: $pane) {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsPane.general)
            modelsTab
                .tabItem { Label("Models", systemImage: "shippingbox") }
                .tag(SettingsPane.models)
            RecordingStorageView()
                .tabItem { Label("Storage", systemImage: "internaldrive") }
                .tag(SettingsPane.storage)
            AboutView()
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag(SettingsPane.about)
        }
        .frame(minWidth: 480, idealWidth: 560, minHeight: 360, idealHeight: 420)
        .scenePadding()
        .onAppear {
            // Make Settings reachable from Command-Tab while its window is open.
            NSApp.setActivationPolicy(.regular)
            WindowFocus.bringToFront()
            // User may have toggled login item state in System Settings since last view.
            loginItem.refresh()
        }
        .onDisappear {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    // MARK: - General

    private var generalTab: some View {
        Form {
            Section("Output") {
                ViewThatFits(in: .horizontal) {
                    LabeledContent("Vault folder") {
                        HStack {
                            vaultLocation
                            vaultActions
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Vault folder")
                        vaultLocation
                        vaultActions
                    }
                }
                if let bookmarkError { Text(bookmarkError).foregroundStyle(.red) }
                Picker("Output language", selection: $outputLanguage) {
                    Text("Match meeting").tag("match")
                    Text("English").tag("english")
                    Text("German").tag("german")
                    Text("Russian").tag("russian")
                }
            }

            Section("Capture") {
                Picker("Audio source", selection: $audioSource) {
                    Text("Remote meeting (mic + system, merged)").tag("merged")
                    Text("In-person (mic only)").tag("mic")
                    Text("System only (advanced)").tag("system")
                }
                .pickerStyle(.radioGroup)
                Picker("Spoken language", selection: $spokenLanguage) {
                    Text("Auto-detect").tag("auto")
                    Text("English").tag("english")
                    Text("German").tag("german")
                    Text("Russian").tag("russian")
                }
                .help("The language spoken in your meetings. A hint improves transcription "
                    + "accuracy for non-English audio; Auto-detect lets the model decide.")
                TextField("Your name", text: $ownerName)
            }

            Section {
                Toggle("Start at login", isOn: Binding(
                    get: { loginItem.isEnabled },
                    set: { loginItem.setEnabled($0) }
                ))
                loginItemFooter
                HStack {
                    Text("First-run guide")
                    Spacer()
                    Button("Re-run…") {
                        onboardingComplete = false
                        openWindow(id: "onboarding")
                    }
                }
            } header: {
                Text("Launch")
            }

            Section {
                TextField(
                    "Skip-list",
                    text: $calendarSkipListRaw,
                    prompt: Text(calendarSkipListPlaceholder),
                    axis: .vertical
                )
                .lineLimit(3...8)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())

                HStack {
                    Spacer()
                    Button("Reset to defaults") {
                        calendarSkipListRaw = calendarSkipListPlaceholder
                    }
                    .disabled(calendarSkipListRaw == calendarSkipListPlaceholder)
                }
            } header: {
                Text("Calendar skip-list")
            } footer: {
                Text("One title per line, case-insensitive. Matching events are treated as non-meetings and excluded from the Start picker. Leave blank to use the defaults shown as placeholder.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var vaultLocation: some View {
        let path = vaultPath.isEmpty ? "Session folder (default)" : vaultPath
        return Text(path)
            .foregroundStyle(vaultPath.isEmpty ? .secondary : .primary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(path)
            .accessibilityLabel("Vault folder")
            .accessibilityValue(path)
    }

    private var vaultActions: some View {
        HStack {
            Button("Choose…", action: chooseVault)
                .accessibilityLabel("Choose Vault Folder")
            if !vaultPath.isEmpty {
                Button("Use Session Folder") {
                    VaultBookmark.clear()
                    bookmarkError = nil
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var modelsTab: some View {
        Form {
            Section {
                Label(catalog.isReady ? "Required models are installed" : "Install required models to record",
                      systemImage: catalog.isReady ? "checkmark.circle" : "arrow.down.circle")
                ForEach(catalog.rows.filter(\.isRequired)) { row in
                    modelRow(row)
                }
            } header: {
                Text("Required for Recording")
            }
            Section("Optional Models") {
                ForEach(catalog.rows.filter { !$0.isRequired }) { row in
                    modelRow(row)
                }
            }
        }
        .formStyle(.grouped)
        .alert("Remove Model?", isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        ), presenting: pendingRemoval) { row in
            Button("Cancel", role: .cancel) {}
            Button("Remove Model", role: .destructive) {
                guard model.canRemoveModels else { return }
                catalog.delete(row.id)
            }
            .disabled(!model.canRemoveModels)
        } message: { row in
            if row.isRequired {
                Text("Removing \(row.spec.displayName) frees \(row.formattedSize). Recording and note processing require this model to be downloaded again.")
            } else {
                Text("Removing \(row.spec.displayName) frees \(row.formattedSize). You can download it again from Models.")
            }
        }
    }

    private func modelRow(_ row: ModelCatalog.Row) -> some View {
        ModelRow(row: row, canRemove: model.canRemoveModels,
                 download: { catalog.download(row.id) },
                 requestRemoval: { pendingRemoval = row })
    }

    @ViewBuilder private var loginItemFooter: some View {
        switch loginItem.state {
        case .disabled, .enabled:
            EmptyView()
        case .requiresApproval:
            HStack(spacing: 6) {
                Label("Approval required in System Settings", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
                Spacer()
                Button("Open Login Items…") { loginItem.openLoginItemsSettings() }
                    .buttonStyle(.link)
            }
        case .unknown(let detail):
            Text("Status: \(detail)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let error = loginItem.lastErrorMessage {
            Text(error)
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func chooseVault() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Vault"
        if panel.runModal() == .OK, let url = panel.url {
            // Bookmark first, then update display. If the bookmark fails we leave the
            // display alone — better to show "(default)" than a path we can't write to.
            do {
                try VaultBookmark.save(url)
                vaultPath = url.path
                bookmarkError = nil
            } catch {
                bookmarkError = error.localizedDescription
            }
        }
    }
}

// MARK: - Row

private struct ModelRow: View {
    let row: ModelCatalog.Row
    let canRemove: Bool
    let download: () -> Void
    let requestRemoval: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.spec.displayName)
                Spacer(minLength: 12)
                action
            }
            Text("\(row.formattedSize) · \(row.spec.license)")
                .font(.caption)
                .foregroundStyle(.secondary)

            switch row.state {
            case .installed:
                Label("Installed", systemImage: "checkmark.circle")
            case .available:
                Label("Not downloaded", systemImage: "arrow.down.circle")
            case .downloading:
                if let fraction = row.downloadFraction {
                    ProgressView(value: fraction) {
                        Text("Downloading")
                    } currentValueLabel: {
                        Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                    }
                    .accessibilityLabel("Downloading \(row.spec.displayName)")
                } else {
                    ProgressView("Downloading \(row.spec.displayName)")
                }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var action: some View {
        switch row.state {
        case .available, .failed:
            Button(row.state == .available ? "Download" : "Retry", action: download)
                .accessibilityLabel(row.state == .available ? "Download \(row.spec.displayName)" : "Retry \(row.spec.displayName)")
        case .installed:
            Button("Remove…", action: requestRemoval)
                .disabled(!canRemove)
                .help(canRemove ? "Remove this model" : "Available when recording and processing have finished")
                .accessibilityLabel("Remove \(row.spec.displayName)")
        case .downloading:
            EmptyView()
        }
    }
}
