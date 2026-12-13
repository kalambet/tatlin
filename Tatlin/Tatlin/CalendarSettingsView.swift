import EventKit
import SwiftUI
import TatlinKit

struct CalendarSettingsView: View {
    let google: GoogleCalendarConnection
    @AppStorage("useLocalCalendar") private var useLocal = false
    @AppStorage("selectedLocalCalendars") private var selectionData = Data()
    @AppStorage("calendarSkipList") private var skipList = ""
    @Environment(\.appearsActive) private var appearsActive
    @State private var authorization = EKEventStore.authorizationStatus(for: .event)
    @State private var calendars: [LocalCalendar] = []
    @State private var error: String?

    static var selectedLocalIDs: Set<String> {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "useLocalCalendar") else { return [] }
        return decodeSelection(defaults.data(forKey: "selectedLocalCalendars") ?? Data())
    }

    private static func decodeSelection(_ data: Data) -> Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    private var selected: Set<String> { Self.decodeSelection(selectionData) }
    private var unavailable: Set<String> { selected.subtracting(calendars.map(\.id)) }

    var body: some View {
        Form {
            localSection
            GoogleCalendarSettingsView(connection: google)
            Section("Calendar Skip List") {
                TextField("Ignored event titles", text: $skipList,
                          prompt: Text(defaultSkipList.joined(separator: "\n")), axis: .vertical)
                    .lineLimit(3...8)
                    .textFieldStyle(.roundedBorder)
                Button("Reset to Defaults") { skipList = "" }.disabled(skipList.isEmpty)
                Text("Enter one title per line. Leave empty to use the default list.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { refresh() }
        .onChange(of: appearsActive) { _, active in if active { refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in refresh() }
    }

    private var localSection: some View {
        Section("macOS Calendar") {
            Toggle("Use macOS Calendar for meeting details", isOn: $useLocal)
                .toggleStyle(.checkbox)
                .disabled(authorization != .fullAccess)
            if authorization == .fullAccess {
                if calendars.isEmpty {
                    Text("No calendars are available.").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(calendars, id: \.id) { calendar in
                                Toggle(isOn: selection(for: calendar.id)) {
                                    CalendarChoiceLabel(name: calendar.title, account: calendar.account, color: calendar.color)
                                }
                                .toggleStyle(.checkbox)
                            }
                        }
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 180)
                    .disabled(!useLocal)
                }
                if !unavailable.isEmpty {
                    Label("Previously selected calendars are unavailable. Review your selection.",
                          systemImage: "exclamationmark.triangle")
                    Button("Clear Unavailable Selections") { save(selected.subtracting(unavailable)) }
                } else if selected.isEmpty {
                    Text("Check the calendars Tatlin can use for meeting titles.")
                        .foregroundStyle(.secondary)
                }
                Button("Refresh Calendars", action: refresh)
            } else if authorization == .denied || authorization == .restricted {
                Button("Open Calendar Privacy Settings…") { OnboardingController().openCalendarSettings() }
            } else {
                Button("Connect…") {
                    Task {
                        let granted = await CalendarService().requestAccess()
                        if granted { useLocal = true }
                        else { error = "Tatlin needs calendar access to list your calendars." }
                        refresh()
                    }
                }
            }
            if let error, authorization != .fullAccess { Text(error).foregroundStyle(.secondary) }
        }
    }

    private func selection(for id: String) -> Binding<Bool> {
        Binding(get: { selected.contains(id) }, set: { enabled in
            var next = selected
            if enabled { next.insert(id) }
            else { next.remove(id) }
            save(next)
        })
    }

    private func save(_ ids: Set<String>) {
        if let data = try? JSONEncoder().encode(ids) { selectionData = data }
    }

    private func refresh() {
        authorization = EKEventStore.authorizationStatus(for: .event)
        calendars = CalendarService().localCalendars()
    }
}

struct CalendarChoiceLabel: View {
    let name: String
    let account: String
    let color: String?

    var body: some View {
        HStack(spacing: 6) {
            if let color, let rgb = UInt32(color.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) {
                Circle()
                    .fill(Color(red: Double(rgb >> 16 & 255) / 255,
                                green: Double(rgb >> 8 & 255) / 255,
                                blue: Double(rgb & 255) / 255))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
            }
            Text(name)
            if !account.isEmpty { Text(account).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}
