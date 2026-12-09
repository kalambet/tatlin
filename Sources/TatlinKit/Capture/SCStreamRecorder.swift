import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import OSLog
import ScreenCaptureKit

// MARK: - Errors

/// Capture-phase failures surfaced to the CLI / app layer.
public enum CaptureError: Error, Sendable {
    /// Screen recording / system audio TCC permission was denied or revoked.
    case screenCapturePermissionDenied
    /// Microphone TCC permission was denied or revoked.
    case microphonePermissionDenied
    /// No shareable display content was returned by SCShareableContent.
    case noShareableDisplay
    /// The stream failed to start with an underlying error.
    case streamStartFailed(underlying: Error)
    /// The stream stalled (no buffers received for the watchdog interval) and
    /// could not be restarted.
    case audioWriteFailed(channel: String, reason: String)
    case noRecordedAudio
    case sessionInUse
    case streamStalledUnrecoverable
}

// MARK: - Mutable bridge state

/// Holds live writer references that `StreamBridge` writes to directly on the SCStream
/// callback thread. Isolation is provided by the lock; the actor updates `writers` only
/// between startCapture/stopCapture, when callbacks cannot be in flight.
///
/// Using a dedicated reference type (rather than the actor itself) avoids having to hop
/// CMSampleBuffer — which is not `sending` — across task boundaries.
final class WriterState: @unchecked Sendable {
    enum Channel: String { case system, microphone }
    enum Result { case written, ignored, failed(CaptureError) }
    private let lock = NSLock()
    private var writers: [Channel: AudioFileWriter] = [:]
    private var streamID: UUID?
    private var failure: CaptureError?

    func activate(_ id: UUID?) { lock.withLock { streamID = id } }

    func install(system: AudioFileWriter, microphone: AudioFileWriter) {
        lock.withLock {
            writers = [.system: system, .microphone: microphone]
            failure = nil
        }
    }

    func append(to channel: Channel, stream: UUID, _ write: (AudioFileWriter) throws -> Void) -> Result {
        lock.withLock {
            guard streamID == stream, failure == nil, let writer = writers[channel] else { return .ignored }
            do {
                try write(writer)
                return .written
            } catch {
                let error = CaptureError.audioWriteFailed(channel: channel.rawValue, reason: error.localizedDescription)
                failure = error
                return .failed(error)
            }
        }
    }

    var writeFailure: CaptureError? { lock.withLock { failure } }

    @discardableResult
    func close() -> CaptureError? {
        lock.withLock {
            for writer in writers.values { writer.close() }
            writers.removeAll()
            return failure
        }
    }
}

// MARK: - Delegate bridge

/// Bridges `SCStreamOutput` and `SCStreamDelegate` callbacks (ObjC class protocols) into
/// the `SCStreamRecorder` actor.
///
/// Audio samples are written to `WriterState` on the SCStream callback thread to avoid
/// sending non-`sending` CMSampleBuffers across task boundaries. Only timestamp ticks
/// (lightweight value types) are forwarded to the actor.
private final class StreamBridge: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    // @unchecked Sendable: `recorder` and `writers` are set once at init; `recorder` is an
    // actor (safe to call from any thread); `writers` is itself @unchecked Sendable.
    private let recorder: SCStreamRecorder
    let id = UUID()
    let writers: WriterState
    let origin: CMTime

    init(recorder: SCStreamRecorder, writers: WriterState, origin: CMTime) {
        self.origin = origin
        self.recorder = recorder
        self.writers = writers
    }

    // MARK: SCStreamOutput

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        let channel: WriterState.Channel
        switch outputType {
        case .audio: channel = .system
        case .microphone: channel = .microphone
        default: return
        }
        guard CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }
        let result = writers.append(to: channel, stream: id) { writer in
            guard let clock = stream.synchronizationClock else { throw AudioFileWriter.AudioWriterError.invalidTimestamp }
            let hostTime = clock.convertTime(sampleBuffer.presentationTimeStamp, to: CMClock.hostTimeClock)
            let frame = try AudioFileWriter.frameOffset(at: hostTime, origin: origin, now: CMClock.hostTimeClock.time)
            try writer.append(sampleBuffer, at: frame)
        }
        switch result {
        case .written: Task { await recorder.didWrite(channel, source: id) }
        case .failed(let error): Task { await recorder.writerFailed(error, source: id) }
        case .ignored: break
        }
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { await recorder.streamDidStop(with: error, source: id) }
    }
}

// MARK: - Recorder

/// Dual-channel SCStream recorder: system audio → `raw-system.wav`, mic → `raw-mic.wav`.
///
/// Architecture (plan.md ADR-1, M1.2, M1.5):
/// - `SCStreamConfiguration` with `capturesAudio + captureMicrophone`, 48 kHz mono, minimal 2×2 video.
/// - Two WAV writers share one host-clock origin across stream replacements.
/// - A **watchdog** timer restarts the stream + flushes WAVs if no buffers arrive for `watchdogInterval`.
///
/// All mutable state is confined to this actor; `StreamBridge` / `WriterState` handle
/// cross-thread audio writing under a lock.
@available(macOS 15, *)
public actor SCStreamRecorder {
    // MARK: - Configuration

    /// Seconds without a buffer before the watchdog triggers a stream restart.
    public nonisolated let watchdogInterval: TimeInterval

    /// Optional explicit mic device ID (pass `nil` to use the system default).
    public nonisolated let microphoneDeviceID: String?

    /// Called once if capture stalls and can't be recovered after sustained retries, so the
    /// app can surface a failure instead of appearing to record forever.
    private let onUnrecoverableFailure: (@Sendable (CaptureError) -> Void)?

    /// `log show --predicate 'subsystem == "dev.kalambet.tatlin" && category == "capture"'`
    private nonisolated let log = Logger(subsystem: "dev.kalambet.tatlin", category: "capture")
    private nonisolated let routeListenerQueue = DispatchQueue(label: "dev.kalambet.tatlin.route-listener")

    // MARK: - State

    private var stream: SCStream?
    private var bridge: StreamBridge?
    private let writers = WriterState()

    private var captureLease: CaptureLease?
    private var sessionID: String?
    private var store: SessionStore?

    private var watchdogTask: Task<Void, Never>?
    private var lastSystemBufferTime: Date = .distantPast
    private var lastMicBufferTime: Date = .distantPast
    /// Guards against overlapping restarts (the watchdog tick and the stream-stopped
    /// delegate callback can both try to restart at once).
    private var isRestarting = false
    /// Consecutive failed restart attempts, reset on success. Crossing the max means we give
    /// up — loudly, via `onUnrecoverableFailure`.
    private var consecutiveRestartFailures = 0
    private let maxConsecutiveRestartFailures = 10   // ≈ 2–3 min of retrying at the watchdog cadence

    /// Pending debounced restart after an audio route change.
    private var routeSettleTask: Task<Void, Never>?
    private var routeListenerBlock: AudioObjectPropertyListenerBlock?

    private var stopping: Task<Void, Error>?
    private var isRecording = false

    // MARK: - Init

    public init(
        watchdogInterval: TimeInterval = 15,
        microphoneDeviceID: String? = nil,
        onUnrecoverableFailure: (@Sendable (CaptureError) -> Void)? = nil
    ) {
        self.watchdogInterval = watchdogInterval
        self.microphoneDeviceID = microphoneDeviceID
        self.onUnrecoverableFailure = onUnrecoverableFailure
    }

    // MARK: - Public API

    /// Start recording into `store`'s session directory for `session`.
    ///
    /// Creates `raw-system.wav` and `raw-mic.wav` immediately so partial recordings
    /// survive a crash. Resolves the main display via `SCShareableContent`.
    public func start(session: Session, store: SessionStore) async throws {
        guard captureLease == nil, stopping == nil else { throw CaptureError.sessionInUse }

        guard let lease = try CaptureLease(directory: store.directory(for: session.id)) else { throw CaptureError.sessionInUse }
        captureLease = lease
        defer { if !isRecording, captureLease === lease { writers.close(); captureLease = nil } }
        var active = try store.load(id: session.id)
        active.captureStatus = .recording
        try store.write(active)
        isRestarting = false
        consecutiveRestartFailures = 0
        self.sessionID = session.id
        self.store = store

        let systemURL = store.artifactURL(for: session.id, named: session.systemAudioFile)
        let micURL = store.artifactURL(for: session.id, named: session.micAudioFile)

        let sysWriter = AudioFileWriter(url: systemURL)
        let mWriter = AudioFileWriter(url: micURL)
        try sysWriter.open()
        try mWriter.open()
        writers.install(system: sysWriter, microphone: mWriter)

        let bridge = StreamBridge(recorder: self, writers: writers, origin: CMClock.hostTimeClock.time)
        self.bridge = bridge
        writers.activate(bridge.id)

        let stream = try await buildStream(delegate: bridge)

        do {
            // Register a (discarded) screen output as well: the config carries a minimal
            // video track, and with no `.screen` consumer SCStream floods the log with
            // "stream output NOT found. Dropping frame" for every frame.
            try stream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: nil)
            try stream.addStreamOutput(bridge, type: .audio, sampleHandlerQueue: nil)
            try stream.addStreamOutput(bridge, type: .microphone, sampleHandlerQueue: nil)
            try await stream.startCapture()
        } catch {
            throw CaptureError.streamStartFailed(underlying: error)
        }

        self.stream = stream
        isRecording = true
        if let failure = writers.writeFailure {
            try? await stop()
            throw failure
        }

        lastSystemBufferTime = Date()
        lastMicBufferTime = Date()
        startWatchdog()
        startRouteListener()
        log.notice("capture started: session=\(session.id, privacy: .public)")
    }

    /// Stop recording, flush WAVs, and mark the capture stage complete in `session.json`.
    public func stop() async throws {
        if let stopping { return try await stopping.value }
        guard isRecording else { return }
        isRecording = false
        let task = Task { try await finishStopping() }
        stopping = task
        defer { stopping = nil }
        try await task.value
    }

    private func finishStopping() async throws {
        log.notice("capture stopping")

        stopRouteListener()
        watchdogTask?.cancel()
        watchdogTask = nil

        if let stream {
            try? await stream.stopCapture()
            self.stream = nil
        }
        bridge = nil

        // Finalize writers after stopCapture returns (no more callbacks in flight).
        let failure = writers.close()

        defer { captureLease = nil; sessionID = nil; store = nil }
        if let id = sessionID, let store {
            let usable = try store.finishCapture(id: id, interrupted: failure != nil)
            if let failure { throw failure }
            guard usable else { throw CaptureError.noRecordedAudio }
        }
    }

    func writerFailed(_ error: CaptureError, source: UUID) async {
        guard bridge?.id == source, isRecording else { return }
        do { try await stop() } catch { /* stop finalized the partial recording */ }
        onUnrecoverableFailure?(error)
    }

    func didWrite(_ channel: WriterState.Channel, source: UUID) {
        guard bridge?.id == source, isRecording else { return }
        switch channel {
        case .system: lastSystemBufferTime = Date()
        case .microphone: lastMicBufferTime = Date()
        }
    }

    func streamDidStop(with error: Error, source: UUID) async {
        guard bridge?.id == source, isRecording else { return }
        await attemptRestart(reason: "stream stopped: \(error)")
    }

    // MARK: - Private helpers

    private func buildStream(delegate: SCStreamDelegate? = nil) async throws -> SCStream {
        // Verify TCC permissions by attempting to list shareable content.
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.screenCapturePermissionDenied
        }
        guard let display = content.displays.first else {
            throw CaptureError.noShareableDisplay
        }

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])

        let config = SCStreamConfiguration()
        // Audio capture (system output, e.g. Zoom/Teams/Meet).
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        // Microphone capture (owner's voice) — macOS 15+.
        config.captureMicrophone = true
        if let deviceID = microphoneDeviceID {
            config.microphoneCaptureDeviceID = deviceID
        }
        config.sampleRate = 48_000
        config.channelCount = 1

        // Minimal video track is required by SCStream; we discard every frame.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1) // 1 fps max

        return SCStream(filter: filter, configuration: config, delegate: delegate)
    }

    // MARK: - Watchdog

    private func startWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(watchdogInterval))
                guard !Task.isCancelled else { break }
                await checkWatchdog()
            }
        }
    }

    private func checkWatchdog() async {
        guard isRecording, !isRestarting else { return }
        let now = Date()
        let systemStalled = now.timeIntervalSince(lastSystemBufferTime) > watchdogInterval
        let micStalled = now.timeIntervalSince(lastMicBufferTime) > watchdogInterval
        // Restart only when BOTH channels go silent. A healthy stream always delivers mic
        // buffers (silence included), so a quiet *remote* (system) channel on its own is
        // normal — late arrivals and pre-call lulls must not trip the watchdog.
        if systemStalled && micStalled {
            await attemptRestart(reason: "no audio buffers for >\(Int(watchdogInterval))s")
        }
    }

    /// Rebuild the SCStream after a stall or a stream-stopped delegate callback.
    ///
    /// Hard-won correctness points:
    /// - **Don't touch the writers.** They append to the same files across restarts; a new
    ///   stream on the same bridge keeps writing where we left off. Closing/reopening risked
    ///   truncating the partial recording.
    /// - **Back off before `startCapture`.** Tearing a stream down and immediately starting a
    ///   new one throws `-3818 "Stream failed to start audio"` — the audio unit hasn't been
    ///   released yet, especially with Bluetooth I/O (AirPods) renegotiating.
    /// - **Never give up silently.** After sustained failure, fire `onUnrecoverableFailure`
    ///   so the app shows it instead of leaving the menu saying "Recording…".
    private func attemptRestart(reason: String) async {
        guard isRecording, !isRestarting, let lease = captureLease else { return }
        isRestarting = true
        defer { if captureLease === lease { isRestarting = false } }

        // The old stream may already be stopped (delegate path) — ignore the resulting
        // -3808 "already stopped" error.
        if let old = stream {
            stream = nil
            try? await old.stopCapture()
        }

        guard isRecording, captureLease === lease else { return }
        // Let the audio unit settle before restarting; grow the wait as failures accrue.
        let backoff = min(0.5 * Double(consecutiveRestartFailures + 1), 3.0)
        log.notice("restart: \(reason, privacy: .public) — backoff \(backoff, format: .fixed(precision: 1))s")
        try? await Task.sleep(for: .seconds(backoff))
        guard isRecording, captureLease === lease else { return }

        do {
            guard let origin = bridge?.origin else { return }
            let bridge = StreamBridge(recorder: self, writers: writers, origin: origin)
            let newStream = try await buildStream(delegate: bridge)
            guard isRecording, captureLease === lease else { return }
            self.bridge = bridge
            writers.activate(bridge.id)
            try newStream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: nil)
            try newStream.addStreamOutput(bridge, type: .audio, sampleHandlerQueue: nil)
            try newStream.addStreamOutput(bridge, type: .microphone, sampleHandlerQueue: nil)
            try await newStream.startCapture()
            guard isRecording, captureLease === lease else {
                try? await newStream.stopCapture()
                return
            }
            stream = newStream
            lastSystemBufferTime = Date()
            lastMicBufferTime = Date()
            consecutiveRestartFailures = 0
            log.notice("restart succeeded")
        } catch {
            guard isRecording, captureLease === lease else { return }
            consecutiveRestartFailures += 1
            log.error("restart failed (\(self.consecutiveRestartFailures)/\(self.maxConsecutiveRestartFailures)): \(error.localizedDescription, privacy: .public)")
            guard consecutiveRestartFailures < maxConsecutiveRestartFailures else {
                // Out of road: stop cleanly, finalize the partial WAVs so they survive, and
                // tell the app. The session stays resumable from whatever we captured.
                isRecording = false
                log.error("capture unrecoverable — surfacing failure")
                stopRouteListener()
                watchdogTask?.cancel()
                watchdogTask = nil
                writers.close()
                bridge = nil
                if let sessionID, let store { _ = try? store.finishCapture(id: sessionID, interrupted: true) }
                captureLease = nil
                onUnrecoverableFailure?(.streamStalledUnrecoverable)
                return
            }
            // Otherwise the next watchdog tick retries with a longer backoff.
        }
    }

    // MARK: - Audio route changes

    private static let routeSelectors: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDefaultInputDevice,
    ]

    /// Watch for default audio-device changes. An AirPods (Bluetooth) device switching into
    /// call/headset mode at the start of a meeting can leave SCStream's system-audio tap
    /// desynced and silent while the mic stays healthy — and the buffer watchdog can't see it,
    /// because silent buffers still arrive. Re-establishing the stream on a route change picks
    /// up the settled audio config.
    private func startRouteListener() {
        let session = sessionID
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            Task { await self.handleRouteChange(session: session) }
        }
        routeListenerBlock = block
        for selector in Self.routeSelectors {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &addr, routeListenerQueue, block
            )
        }
    }

    private func stopRouteListener() {
        routeSettleTask?.cancel()
        routeSettleTask = nil
        guard let block = routeListenerBlock else { return }
        for selector in Self.routeSelectors {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &addr, routeListenerQueue, block
            )
        }
        routeListenerBlock = nil
    }

    /// Debounced — route changes fire in bursts; re-establish once the route settles.
    private func handleRouteChange(session: String?) {
        guard session == sessionID, isRecording else { return }
        log.notice("audio route changed — re-establishing capture once it settles")
        routeSettleTask?.cancel()
        routeSettleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            await self?.attemptRestart(reason: "audio route changed")
        }
    }
}
