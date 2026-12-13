import SwiftUI
import TatlinKit

struct EventPickerView: View {
    let model: AppModel

    var body: some View {
        if let prompt = model.namingPrompt {
            NamingForm(model: model, prompt: prompt)
                .id(prompt.id)
        }
    }
}

private struct NamingForm: View {
    let model: AppModel
    let prompt: AppModel.NamingPrompt
    @Environment(\.dismissWindow) private var dismissWindow
    @FocusState private var nameFocused: Bool
    @State private var title = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch prompt.name.state {
            case .chooseEvent(let events, let unavailable):
                Text("Choose a Meeting").font(.headline)
                recordingDate
                unavailableMessage(unavailable)
                List(Array(events.enumerated()), id: \.offset) { _, event in
                    Button { submit(event.title, event: event) } label: {
                        VStack(alignment: .leading) {
                            Text(event.title)
                            Text(details(for: event)).font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.bordered)
                .frame(minHeight: 160, idealHeight: 200)
                nameField
                HStack {
                    Button("Use Default Name") { submit("") }
                    Spacer()
                    Button("Use Custom Name") { submit(title) }
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut(.defaultAction)
                }

            case .optionalName(let unavailable):
                Text("Name Recording").font(.headline)
                recordingDate
                unavailableMessage(unavailable)
                nameField
                HStack {
                    Text("Leave blank to use the recording time.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Done") { submit(title) }.keyboardShortcut(.defaultAction)
                }

            case .lookingUp, .decided:
                EmptyView()
            }
        }
        .padding(20)
        .frame(minWidth: 420, idealWidth: 480)
        .onAppear {
            WindowFocus.bringToFront(titled: "Name Recording")
            if case .optionalName = prompt.name.state { nameFocused = true }
        }
        .onDisappear { model.closeNamingWindow(prompt.id) }
    }

    private var recordingDate: some View {
        Text(prompt.date.formatted(date: .abbreviated, time: .shortened))
            .foregroundStyle(.secondary)
    }

    private var nameField: some View {
        TextField("Recording name", text: $title)
            .textFieldStyle(.roundedBorder)
            .focused($nameFocused)
    }

    @ViewBuilder private func unavailableMessage(_ sources: [String]) -> some View {
        if !sources.isEmpty {
            Label("Calendar unavailable: \(sources.joined(separator: ", "))", systemImage: "exclamationmark.triangle")
                .font(.callout)
        }
    }

    private func submit(_ title: String, event: EventSnapshot? = nil) {
        model.submitName(for: prompt, title: title, event: event)
        if model.namingPrompt?.id != prompt.id { dismissWindow(id: "event-picker") }
    }

    private func details(for event: EventSnapshot) -> String {
        var items = [event.providerName, event.calendarTitle].compactMap { $0 }
        if let start = event.startDate, let end = event.endDate {
            items.append("\(start.formatted(date: .omitted, time: .shortened))–\(end.formatted(date: .omitted, time: .shortened))")
        }
        if !event.attendees.isEmpty { items.append("\(event.attendees.count) invited") }
        return items.joined(separator: " · ")
    }
}
