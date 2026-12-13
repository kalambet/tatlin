import SwiftUI
import TatlinKit

struct GoogleCalendarSettingsView: View {
    let connection: GoogleCalendarConnection
    @AppStorage("selectedGoogleCalendars") private var data = Data()

    static func selectedIDs(for account: String?) -> Set<String> {
        guard let account, let data = UserDefaults.standard.data(forKey: "selectedGoogleCalendars") else { return [] }
        return decode(data)[account] ?? []
    }

    private static func decode(_ data: Data) -> [String: Set<String>] {
        (try? JSONDecoder().decode([String: Set<String>].self, from: data)) ?? [:]
    }

    var body: some View {
        Section("Google Calendar") {
            if let account = connection.accountID {
                LabeledContent("Connected Account", value: account)
                let calendars = connection.calendars.filter(\.canReadEvents)
                if !calendars.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(calendars, id: \.id) { calendar in
                                Toggle(isOn: selected(calendar.id, for: account)) {
                                    CalendarChoiceLabel(name: calendar.title, account: "", color: calendar.backgroundColor)
                                }
                                .toggleStyle(.checkbox)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                    }
                    .frame(maxHeight: 180)
                }
                HStack {
                    Button("Refresh Calendars") { connection.refresh() }
                    Button("Reconnect…") { connection.reconnect() }
                    Button("Disconnect") { connection.disconnect() }
                }
                .disabled(connection.busy)
            } else {
                Button("Connect…") { connection.connect() }.disabled(connection.busy)
                Text(connection.hasConfiguredClient
                     ? "Sign in with Google in your browser."
                     : "Choose a Desktop app OAuth client JSON from your Google Cloud project.")
                    .foregroundStyle(.secondary)
                if !connection.hasConfiguredClient {
                    Button("Import OAuth Client…") { connection.importDesktopClient() }
                        .disabled(connection.busy)
                }
            }
            if connection.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { connection.cancel() }
                }
            }
            if let issue = connection.issue { Label(issue, systemImage: "exclamationmark.triangle") }
        }
        .task {
            if connection.calendars.isEmpty { connection.refresh() }
        }
    }

    private func selected(_ id: String, for account: String) -> Binding<Bool> {
        Binding(get: { Self.decode(data)[account]?.contains(id) == true }, set: { enabled in
            var selection = Self.decode(data)
            if enabled { selection[account, default: []].insert(id) }
            else { selection[account]?.remove(id) }
            if let encoded = try? JSONEncoder().encode(selection) { data = encoded }
        })
    }
}
