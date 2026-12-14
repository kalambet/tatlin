import AppKit
import Foundation
import Observation
import OSLog
import TatlinKit
import TatlinML
import UserNotifications

/// How the menu bar label should render the current state: a custom asset-catalog
/// template image, or an SF Symbol. Lets `AppModel` stay the single source of truth
/// without importing SwiftUI.
enum MenuBarIcon: Equatable {
    case asset(String)
    case symbol(String)
}

/// Drives capture + the batch pipeline and exposes observable status to the menubar UI.
/// `@MainActor` so SwiftUI can read its state directly; heavy ML work runs off-main inside
/// the engine actors (`ParakeetEngine`, `FluidDiarizer`, `QwenSummarizer`) and `ModelHost`.
@MainActor
@Observable
final class AppModel {

    /// Capture state — deliberately independent of processing so a new recording can start
    /// the instant the previous one stops (its pipeline runs in the background queue below).
    enum Capture: Equatable { case idle, starting, recording, stopping }
    private(set) var capture: Capture = .idle

    /// A session waiting for (or undergoing) the batch pipeline.
    struct PipelineJob: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
    }
    /// Background processing queue; `first` is the job currently running. Drains serially so
    /// only one pipeline is resident at a time (ADR-11 model residency / 64 GB ceiling).
    private(set) var processing: [PipelineJob] = []
    /// Live progress message for the running job.
    private(set) var processingMessage: String?
    private var processingTask: Task<Void, Never>?

    /// Terminal outcome of the most recent pipeline, for the menu's status line. Cleared when
    /// a new recording starts.
    enum LastResult: Equatable { case none, done, failed(String) }
    private(set) var lastResult: LastResult = .none

    private(set) var exportNotice: String?
    var lastOutput: URL?
    /// ID of the most recently completed (or in-flight) session — drives the M3.5
    /// speaker-naming entry point in the menubar popover.
    var lastSessionID: String?
    /// Token bumped each time the user opens the speaker-naming window so SwiftUI
    /// `.onChange` fires even when called repeatedly.
    var speakerNamingToken: UUID?
    private var recoverableSessions: [Session] = []

    var unfinishedSessions: [Session] {
        recoverableSessions.filter { session in
            currentID != session.id && !processing.contains(where: { $0.id == session.id })
        }
    }

    func canResume(_ session: Session) -> Bool {
        capture == .idle && session.canResumeRecording && !finaliseAfterNaming.contains(session.id)
    }
    struct NamingPrompt: Identifiable {
        let sessionID: String
        let date: Date
        let name: RecordingName
        var id: UUID { name.token }
    }

    private(set) var namingPrompt: NamingPrompt?
    private(set) var namingToken: UUID?
    private(set) var pendingNames: [NamingPrompt] = []
    private(set) var namingNotice: String?
    private(set) var captureStatus: SCStreamRecorder.Status = .recording
    private var finaliseAfterNaming: Set<String> = []

    var isRecording: Bool { capture == .recording }
    /// True while a Start is in flight (engine spinning up). Blocks a re-entrant Start and
    /// drives the menu-bar glyph immediately, so a slow start can't invite a double-click.
    var isStarting: Bool { capture == .starting }
    var isProcessing: Bool { !processing.isEmpty }

    var menuStatusText: String {
        switch capture {
        case .starting: return "Starting recording…"
        case .recording:
            switch captureStatus {
            case .recording: return "Recording"
            case .reconnecting: return "Reconnecting…"
            case .quiet: return "No recent audio activity"
            }
        case .stopping: return "Stopping recording…"
        case .idle:
            switch lastResult {
            case .none: return isProcessing ? "Ready to record" : "Idle"
            case .done: return "Notes ready"
            case .failed(let message): return message
            }
        }
    }

    var canRemoveModels: Bool { capture == .idle && !isProcessing }

    /// Menu bar glyph (M3.7): recording/starting show the red tower; otherwise the hourglass
    /// while a background pipeline runs; otherwise the idle tower.
    var menuBarIcon: MenuBarIcon {
        if capture != .idle { return .asset("MenuBarTowerRecording") }
        if isProcessing { return .symbol("hourglass") }
        return .asset("MenuBarTower")
    }

    private nonisolated let log = Logger(subsystem: "dev.kalambet.tatlin", category: "app")
    private let store: SessionStore
    private var recorder: SCStreamRecorder?
    private var currentID: String?
    private var captureAttempt: UUID?
    /// Power-management assertion held only while recording, so the Mac doesn't idle-sleep
    /// and silently kill mic capture. nil when not recording. See `preventSleepWhileRecording()`.
    private var sleepAssertion: NSObjectProtocol?

    init() {
        // SessionStore only throws on a filesystem failure creating Application Support —
        // unrecoverable at launch, so fail fast.
        self.store = try! SessionStore()
        lastOutput = UserDefaults.standard.url(forKey: "lastExportURL")
        exportNotice = UserDefaults.standard.string(forKey: "lastExportNotice")
        refreshResumable()
        recoverNames()
        Task {
            _ = try? await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
        }
    }

    func refreshResumable() {
        do {
            recoverableSessions = try store.resumable()
        } catch {
            log.error("could not refresh unfinished sessions: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Event picker (M3.1b)

    func presentName(for id: String) {
        guard let prompt = pendingNames.first(where: { $0.sessionID == id }) else { return }
        namingPrompt = prompt
        namingToken = UUID()
    }

    func closeNamingWindow(_ id: UUID) {
        if namingPrompt?.id == id { namingPrompt = nil }
    }

    func submitName(for prompt: NamingPrompt, title: String, event: EventSnapshot? = nil) {
        do {
            guard var request = try store.recordingName(for: prompt.sessionID),
                  request.token == prompt.id, request.state.needsInput else { return }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let singleLine = trimmed.split(whereSeparator: \.isNewline).joined(separator: " ")
            request.state = .decided(title: singleLine.isEmpty ? Session.defaultTitle(for: prompt.date) : singleLine,
                                     event: event)
            try store.saveRecordingName(request, for: prompt.sessionID)
            if namingPrompt?.id == prompt.id { namingPrompt = nil }
            refreshPendingNames()
            finishNaming(for: prompt.sessionID)
        } catch { namingNotice = error.localizedDescription }
    }

    private func refreshPendingNames() {
        pendingNames = ((try? store.list()) ?? []).compactMap { session in
            guard let name = try? store.recordingName(for: session.id),
                  name.state.needsInput, session.captureStatus != .empty else { return nil }
            return NamingPrompt(sessionID: session.id, date: session.createdAt, name: name)
        }
    }

    private func recoverNames() {
        for session in (try? store.list()) ?? [] {
            guard var name = try? store.recordingName(for: session.id) else { continue }
            if case .lookingUp = name.state {
                name.state = .optionalName(unavailable: [])
                try? store.saveRecordingName(name, for: session.id)
            } else if case .decided = name.state {
                reconcileName(for: session.id)
            }
        }
        refreshPendingNames()
    }

    func retryPendingRenames() {
        namingNotice = nil
        for session in (try? store.list()) ?? [] {
            reconcileName(for: session.id)
        }
    }

    private func reconcileName(for id: String) {
        guard currentID != id, !processing.contains(where: { $0.id == id }),
              let request = try? store.recordingName(for: id), case .decided = request.state else { return }
        let vaultURL = VaultBookmark.access().directory
        defer { vaultURL?.stopAccessingSecurityScopedResource() }
        do {
            if let result = try store.settleRecordingName(for: id), lastOutput == result.previousURL {
                lastOutput = result.url
                UserDefaults.standard.set(result.url, forKey: "lastExportURL")
            }
        } catch { namingNotice = "Recording title update pending. \(error.localizedDescription)" }
    }

    private func finishNaming(for id: String) {
        // Stop keeps currentID until its audio and session metadata have been finalized.
        guard currentID != id, !processing.contains(where: { $0.id == id }) else { return }
        do {
            if try store.recordingName(for: id)?.state.waitsForCalendar == true { return }
            let session = try store.load(id: id)
            let finaliseRequested = finaliseAfterNaming.contains(id)
            guard session.completedStages.contains(.capture),
                  !session.completedStages.contains(.output),
                  session.captureStatus == .finished || (finaliseRequested && session.captureStatus == .interrupted) else { return }
            reconcileName(for: id)
            finaliseAfterNaming.remove(id)
            enqueueProcessing(id, title: (try? store.load(id: id).title) ?? session.title)
        } catch {
            lastResult = .failed(error.localizedDescription)
        }
    }

    private func lookupName(for session: Session, settings: AppSettings, token: UUID) async {
        guard !settings.localCalendarIDs.isEmpty else {
            applyLookup(CalendarLookupResult(), to: session, token: token)
            return
        }
        let service = CalendarService(skipList: settings.calendarSkipList)
        let deadline = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            applyLookup(CalendarLookupResult(unavailableSources: [CalendarService.localSourceName]),
                        to: session, token: token)
        }
        defer { deadline.cancel() }
        let result = await Task.detached {
            service.selectedCandidates(at: session.createdAt, calendarIDs: settings.localCalendarIDs)
        }.value
        applyLookup(result, to: session, token: token)
    }

    private func applyLookup(_ result: CalendarLookupResult, to session: Session, token: UUID) {
        do {
            guard var request = try store.recordingName(for: session.id), request.token == token,
                  case .lookingUp = request.state else { return }
            if let match = result.automaticMatch {
                request.state = .decided(title: match.title, event: match)
            } else if result.events.count > 1 {
                request.state = .chooseEvent(result.events, unavailable: result.unavailableSources)
            } else {
                request.state = .optionalName(unavailable: result.unavailableSources)
            }
            try store.saveRecordingName(request, for: session.id)
            refreshPendingNames()
            if request.state.needsInput, namingPrompt == nil {
                presentName(for: session.id)
            }
            finishNaming(for: session.id)
        } catch {
            namingNotice = error.localizedDescription
        }
    }

    func finalise(_ sessionID: String) {
        guard unfinishedSessions.contains(where: { $0.id == sessionID }) else { return }
        do {
            finaliseAfterNaming.insert(sessionID)
            if try store.recordingName(for: sessionID)?.state.waitsForCalendar == true {
                presentName(for: sessionID)
            } else {
                finishNaming(for: sessionID)
            }
        } catch {
            finaliseAfterNaming.remove(sessionID)
            lastResult = .failed(error.localizedDescription)
        }
    }

    func resumeRecording(_ id: String) {
        guard let session = unfinishedSessions.first(where: { $0.id == id }), canResume(session) else { return }
        start(resuming: id)
    }

    // MARK: - Intent

    func toggle() {
        switch capture {
        case .idle:      start()   // allowed even while a previous session is still processing
        case .starting, .stopping: break     // a Start is already in flight — ignore the re-entry
        case .recording: stop()
        }
    }

    // MARK: - Capture

    private func start(resuming previousID: String? = nil) {
        guard capture == .idle else { return }   // block a re-entrant Start (double-click race)
        capture = .starting                       // synchronous: also flips the glyph immediately
        captureStatus = .recording
        lastResult = .none
        Task { [self] in
            do {
                let free = try RecordingStorage(store: store).availableBytes()
                if RecordingStorage.isLowSpace(free) {
                    let alert = NSAlert()
                    alert.messageText = "Recording storage is low"
                    alert.informativeText = "Less than 2 GB is available. A long meeting may run out of space."
                    alert.addButton(withTitle: "Cancel")
                    alert.addButton(withTitle: "Record anyway")
                    guard alert.runModal() == .alertSecondButtonReturn else { capture = .idle; return }
                }
                let now = Date()
                let settings = AppSettings.current()

                // Start capturing IMMEDIATELY with a default title — resolving the calendar
                // event shouldn't cost us the opening seconds of the meeting. Event metadata is
                // attached just below, once capture is live (same pattern as the M3.1b picker).
                let session: Session
                if let previousID {
                    session = try store.load(id: previousID)
                } else {
                    let proposed = Session.makeID(for: now)
                    let id = FileManager.default.fileExists(atPath: store.directory(for: proposed).path)
                        ? "\(proposed)-\(UUID().uuidString)" : proposed
                    session = Session(id: id, createdAt: now, title: Session.defaultTitle(for: now))
                    _ = try store.create(session)
                }
                let id = session.id
                let attempt = UUID()
                currentID = id
                captureAttempt = attempt

                let recorder = SCStreamRecorder(
                    audioSource: settings.audioSource,
                    autoStopOnQuiet: settings.autoStopOnQuiet,
                    onStatus: { [weak self] status in
                        Task { @MainActor [weak self] in
                            guard let self, self.captureAttempt == attempt, self.isRecording else { return }
                            self.captureStatus = status
                            if status == .quiet { self.notifyQuiet(autoStop: settings.autoStopOnQuiet) }
                        }
                    },
                    onQuietStop: { [weak self] in
                        Task { @MainActor [weak self] in self?.completeCapture(id, attempt: attempt, error: nil) }
                    },
                    onUnrecoverableFailure: { [weak self] error in
                        Task { @MainActor [weak self] in self?.completeCapture(id, attempt: attempt, error: error) }
                    }
                )
                if previousID != nil {
                    try await recorder.resume(sessionID: id, store: store)
                } else {
                    try await recorder.start(session: session, store: store)
                }
                self.recorder = recorder
                capture = .recording
                preventSleepWhileRecording()

                guard previousID == nil else { return }
                let request = RecordingName(state: .lookingUp)
                do {
                    try store.saveRecordingName(request, for: id)
                    await lookupName(for: session, settings: settings, token: request.token)
                } catch {
                    namingNotice = error.localizedDescription
                }
            } catch {
                capture = .idle
                currentID = nil
                captureAttempt = nil
                lastResult = .failed((error as? CaptureError).map(Self.message(for:)) ?? error.localizedDescription)
                refreshResumable()
            }
        }
    }

    private func stop() {
        guard capture == .recording, let id = currentID, let attempt = captureAttempt, let recorder else { return }
        capture = .stopping
        Task {
            do {
                try await recorder.stop()
                completeCapture(id, attempt: attempt, error: nil)
            } catch {
                completeCapture(id, attempt: attempt, error: error)
            }
        }
    }

    func keepRecording() {
        guard let recorder, isRecording, captureStatus == .quiet else { return }
        Task { await recorder.keepRecording() }
    }

    private func completeCapture(_ id: String, attempt: UUID, error: Error?) {
        guard captureAttempt == attempt, capture == .recording || capture == .stopping else { return }
        allowSleep()
        recorder = nil
        currentID = nil
        captureAttempt = nil
        capture = .idle
        captureStatus = .recording
        if let error {
            refreshResumable()
            let message = (error as? CaptureError).map(Self.message(for:)) ?? error.localizedDescription
            let saved = unfinishedSessions.contains(where: { $0.id == id })
            let notice = saved ? "\(message) Find the saved recording under Sessions." : message
            lastResult = .failed(notice)
            notifyCaptureFailed(notice)
            refreshPendingNames()
        } else {
            finishNaming(for: id)
            refreshResumable()
        }
    }

    func drainForTermination() async {
        while isStarting { try? await Task.sleep(for: .milliseconds(50)) }
        // Let an in-flight Stop finish saving its audio first.
        while capture == .stopping { try? await Task.sleep(for: .milliseconds(30)) }
        if let recorder {
            do { try await recorder.stop() } catch { log.error("Quit: \(error.localizedDescription)") }
            self.recorder = nil
        }
        allowSleep()
    }

    // MARK: - Processing queue

    /// Queue a session for the background pipeline and make sure the serial drainer is running.
    private func enqueueProcessing(_ id: String, title: String) {
        guard !processing.contains(where: { $0.id == id }) else { return }
        processing.append(PipelineJob(id: id, title: title))
        if processingTask == nil {
            processingTask = Task { [weak self] in await self?.drainProcessingQueue() }
        }
    }

    /// Run queued pipelines one at a time. Capture is unaffected — you can record while this
    /// runs — but only one pipeline is ever resident, honoring the model-residency ceiling.
    private func drainProcessingQueue() async {
        while let job = processing.first {
            processingMessage = "Starting…"
            do {
                let url = try await runPipeline(job.id)
                lastResult = .done
                lastOutput = url
                UserDefaults.standard.set(url, forKey: "lastExportURL")
                UserDefaults.standard.set(exportNotice, forKey: "lastExportNotice")
                lastSessionID = job.id
                notifyDone(url)
            } catch {
                lastResult = .failed(error.localizedDescription)
            }
            processing.removeFirst()
            reconcileName(for: job.id)
            processingMessage = nil
            refreshResumable()
        }
        processingTask = nil
    }

    /// Hold a power assertion that keeps the system awake while recording, so the mic keeps
    /// capturing when the user steps away. Capture rides on a display-scoped SCStream filter,
    /// so for in-person (mic-only) meetings — where no conferencing app keeps the display lit —
    /// we also block *display* sleep, otherwise the 2-minute battery display-sleep can stall
    /// capture. Remote meetings keep the display awake via the call app, so we honor "display
    /// may sleep" there. Idempotent; the token is released in `allowSleep()`.
    private func preventSleepWhileRecording() {
        guard sleepAssertion == nil else { return }
        let options: ProcessInfo.ActivityOptions = AppSettings.current().audioSource == .mic
            ? .idleDisplaySleepDisabled
            : .idleSystemSleepDisabled
        sleepAssertion = ProcessInfo.processInfo.beginActivity(
            options: options,
            reason: "Tatlin is recording meeting audio"
        )
    }

    /// Release the recording sleep assertion, letting the Mac idle-sleep normally again.
    private func allowSleep() {
        guard let sleepAssertion else { return }
        ProcessInfo.processInfo.endActivity(sleepAssertion)
        self.sleepAssertion = nil
    }

    // MARK: - Pipeline

    /// Run stages 2–7 for a session and return the written notes URL. Terminal/queue state is
    /// owned by `drainProcessingQueue`; this only reports progress via `processingMessage`.
    private func runPipeline(_ id: String) async throws -> URL {
        let settings = AppSettings.current()
        log.notice("runPipeline id=\(id, privacy: .public) audioSource=\(settings.audioSource.rawValue, privacy: .public)")
        let modelStore = ModelStore(sessionStoreRoot: store.root)
        let trio = try MLEngineFactory.make(store: modelStore, asrBackend: .parakeet)

        let access = VaultBookmark.access()
        let vaultURL = access.directory
        defer { vaultURL?.stopAccessingSecurityScopedResource() }

        let config = BatchPipeline.Config(
            outputLanguage: settings.outputLanguage,
            ownerName: settings.ownerName,
            vaultDirectory: vaultURL,
            audioSource: settings.audioSource,
            languageHint: settings.spokenLanguage
        )
        let pipeline = BatchPipeline(
            store: store, asr: trio.asr, diarizer: trio.diarizer, llm: trio.llm, config: config
        )

        let output = try await pipeline.run(sessionID: id, fromStage: .output) { progress in
            Task { @MainActor in
                self.processingMessage = progress.message
            }
        }
        switch access {
        case .unavailable(let path):
            exportNotice = "Vault unavailable (" + path + "). Notes saved in the session folder."
        case .sessionOnly, .granted:
            exportNotice = nil
        }
        return output
    }

    // MARK: - Speaker naming (M3.5)

    /// Row shown by `SpeakerNamingView` — one diarizer label that has a representative
    /// embedding the user could enroll under a real name.
    struct SpeakerNamingCandidate: Identifiable, Sendable {
        let label: String
        let sampleText: String
        let embedding: SpeakerEmbedding
        var id: String { label }
    }

    /// Bump the token so the speaker-naming window opens.
    func presentSpeakerNaming() {
        guard lastSessionID != nil else { return }
        speakerNamingToken = UUID()
    }

    /// Read `diarization.json` + `aligned.json` for `lastSessionID` and produce one
    /// candidate per diarizer label that has an embedding, with a short sample of what
    /// that voice said for visual disambiguation.
    func loadNamingCandidates() throws -> [SpeakerNamingCandidate] {
        guard let id = lastSessionID else { return [] }
        let dir = store.directory(for: id)
        let diarization = try Self.readJSON(Diarization.self, from: dir.appendingPathComponent("diarization.json"))
        let aligned = (try? Self.readJSON(AlignedTranscript.self, from: dir.appendingPathComponent("aligned.json")))
            ?? AlignedTranscript(words: [], segments: [])

        // First text we see per speaker label, capped so the row stays readable.
        var samples: [String: String] = [:]
        for seg in aligned.segments {
            guard samples[seg.speaker] == nil else { continue }
            samples[seg.speaker] = String(seg.text.prefix(140))
        }

        return diarization.embeddings
            .map { SpeakerNamingCandidate(label: $0.key, sampleText: samples[$0.key] ?? "", embedding: $0.value) }
            .sorted { $0.label < $1.label }
    }

    /// Enroll a batch of label → real-name pairs into `EnrollmentStore`. Returns the number
    /// of profiles actually saved.
    @discardableResult
    func enrollSpeakers(_ names: [String: String]) -> Int {
        let store = EnrollmentStore(root: self.store.root)
        var profiles = (try? store.load()) ?? [:]
        var written = 0
        // Need the diarization embeddings for the labels we're enrolling.
        guard let id = lastSessionID else { return 0 }
        let dir = self.store.directory(for: id)
        guard let diarization = try? Self.readJSON(Diarization.self, from: dir.appendingPathComponent("diarization.json")) else {
            return 0
        }
        for (label, name) in names {
            guard let embedding = diarization.embeddings[label] else { continue }
            profiles[name] = embedding
            written += 1
        }
        try? store.save(profiles)
        return written
    }

    private static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Helpers

    private func notifyDone(_ url: URL) {
        let content = UNMutableNotificationContent()
        content.title = "Tatlin — notes ready"
        content.body = [exportNotice, url.path].compactMap { $0 }.joined(separator: "\n")
        let request = UNNotificationRequest(
            identifier: UUID().uuidString, content: content, trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    private func notifyCaptureFailed(_ message: String) {
        let content = UNMutableNotificationContent()
        content.title = "Tatlin — recording interrupted"
        content.body = message
        let request = UNNotificationRequest(
            identifier: UUID().uuidString, content: content, trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    private func notifyQuiet(autoStop: Bool) {
        let content = UNMutableNotificationContent()
        content.title = "Tatlin — recording is quiet"
        content.body = autoStop
            ? "Tatlin will stop in two minutes if it stays quiet. Open Tatlin and choose Keep Recording to continue."
            : "No audio activity for five minutes. Stop recording if the meeting has ended."
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }

    static func message(for error: CaptureError) -> String {
        switch error {
        case .screenCapturePermissionDenied:
            return "Screen & System Audio Recording permission is required. Grant it in "
                + "System Settings ▸ Privacy & Security ▸ Screen Recording, then reopen Tatlin."
        case .microphonePermissionDenied:
            return "Microphone permission is required. Grant it in "
                + "System Settings ▸ Privacy & Security ▸ Microphone."
        case .audioWriteFailed(let channel, let reason):
            return "Couldn’t save \(channel) audio. Check available disk space and the recording device. \(reason)"
        case .noRecordedAudio:
            return "No readable audio was saved. Check the recording permissions and input device."
        case .sessionInUse:
            return "This session is already recording."
        case .noShareableDisplay:
            return "No display available to capture."
        case .streamStartFailed(let underlying):
            return "Couldn't start capture: \(underlying.localizedDescription)"
        case .streamStalledUnrecoverable:
            return "Audio capture stopped and couldn’t reconnect."
        case .finalizationFailed(let underlying):
            return "Tatlin couldn’t verify the recording. \(underlying.localizedDescription)"
        case .captureAlreadySaved:
            return "This session already has saved audio. Open Sessions to continue."
        }
    }
}

/// Snapshot of user settings translated into pipeline types. Single source of truth read by
/// `runPipeline`, mirroring the `@AppStorage` keys written by `SettingsView`.
struct AppSettings {
    static let autoStopOnQuietKey = "autoStopOnQuiet"
    var audioSource: BatchPipeline.AudioSource
    var autoStopOnQuiet: Bool
    var outputLanguage: SummaryPrompt.OutputLanguage
    var ownerName: String
    /// Resolved skip-list: the user's custom entries when non-empty, else `defaultSkipList`.
    var calendarSkipList: [String]
    var localCalendarIDs: Set<String>
    /// Spoken-language hint for ASR; `nil` = auto-detect (engine default).
    var spokenLanguage: String?

    static func current() -> AppSettings {
        let defaults = UserDefaults.standard
        let source = BatchPipeline.AudioSource(rawValue: defaults.string(forKey: "audioSource") ?? "merged") ?? .merged

        let language: SummaryPrompt.OutputLanguage
        switch defaults.string(forKey: "outputLanguage") ?? "match" {
        case "english": language = .pinned("English")
        case "german":  language = .pinned("Deutsch")
        case "russian": language = .pinned("Русский")
        default:        language = .matchMeeting
        }

        // Spoken language drives ASR's language hint. Parakeet's default is the English name,
        // so pass full English language names; "auto" leaves it nil for engine auto-detection.
        let spoken: String?
        switch defaults.string(forKey: "spokenLanguage") ?? "auto" {
        case "english": spoken = "English"
        case "german":  spoken = "German"
        case "russian": spoken = "Russian"
        default:        spoken = nil
        }

        let owner = defaults.string(forKey: "ownerName") ?? "You"

        // Skip-list: empty editor → defaults; otherwise newline-split + trim + drop blanks.
        let rawSkip = defaults.string(forKey: "calendarSkipList") ?? ""
        let parsed = rawSkip.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let skipList = parsed.isEmpty ? defaultSkipList : parsed

        // Sandboxed (ADR-9a): the only writable vault URL is the one resolved from the
        // stored security-scoped bookmark. A plain path string from @AppStorage is
        // display-only and can't be written to.
        return AppSettings(
            audioSource: source,
            autoStopOnQuiet: defaults.bool(forKey: autoStopOnQuietKey),
            outputLanguage: language,
            ownerName: owner.isEmpty ? "You" : owner,
            calendarSkipList: skipList,
            localCalendarIDs: CalendarSettingsView.selectedLocalIDs,
            spokenLanguage: spoken
        )
    }
}
