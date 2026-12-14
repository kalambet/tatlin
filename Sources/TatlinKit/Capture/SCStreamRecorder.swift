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
    case audioWriteFailed(channel: String, reason: String)
    case noRecordedAudio
    case sessionInUse
    case streamStalledUnrecoverable(detail: String?)
    case finalizationFailed(underlying: Error)
    case captureAlreadySaved
}

// MARK: - Mutable bridge state

/// Holds live writer references that `StreamBridge` writes to directly on the SCStream
/// callback thread. The lock lets finalization detach the writers even if ScreenCaptureKit
/// hasn't finished stopping. Late buffers fail the stream ID check.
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
        let receivedAt = ContinuousClock.now
        var active: Bool?
        let result = writers.append(to: channel, stream: id) { writer in
            guard let clock = stream.synchronizationClock else { throw AudioFileWriter.AudioWriterError.invalidTimestamp }
            let hostTime = clock.convertTime(sampleBuffer.presentationTimeStamp, to: CMClock.hostTimeClock)
            let frame = try AudioFileWriter.frameOffset(at: hostTime, origin: origin, now: CMClock.hostTimeClock.time)
            active = try writer.append(sampleBuffer, at: frame, measure: true)
        }
        switch result {
        case .written:
            if let active { Task { await recorder.didWrite(channel, at: receivedAt, active: active, source: id) } }
        case .failed(let error): Task { await recorder.writerFailed(error, source: id) }
        case .ignored: break
        }
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let stoppedAt = ContinuousClock.now
        Task { await recorder.streamDidStop(with: error, at: stoppedAt, source: id) }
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
    public enum Status: Equatable, Sendable {
        case recording
        case reconnecting
        case quiet
    }

    // MARK: - Configuration

    /// Seconds without a buffer before the watchdog triggers a stream restart.
    public nonisolated let watchdogInterval: TimeInterval

    /// Optional explicit mic device ID (pass `nil` to use the system default).
    public nonisolated let microphoneDeviceID: String?

    /// Called once if capture stalls and can't be recovered after sustained retries, so the
    /// app can surface a failure instead of appearing to record forever.
    private let onUnrecoverableFailure: (@Sendable (CaptureError) -> Void)?
    private let onStatus: (@Sendable (Status) -> Void)?
    private let onQuietStop: (@Sendable () -> Void)?
    private let audioSource: BatchPipeline.AudioSource
    private let autoStopOnQuiet: Bool

    /// `log show --predicate 'subsystem == "dev.kalambet.tatlin" && category == "capture"'`
    private nonisolated let log = Logger(subsystem: "dev.kalambet.tatlin", category: "capture")
    private nonisolated let routeListenerQueue = DispatchQueue(label: "dev.kalambet.tatlin.route-listener")

    // MARK: - State

    private var stream: SCStream?
    private var bridge: StreamBridge?
    private var acceptingStreamID: UUID?
    private let writers = WriterState()

    private var captureLease: CaptureLease?
    private var captureID: UUID?
    private var sessionID: String?
    private var store: SessionStore?

    private var watchdogTask: Task<Void, Never>?
    private var health: CaptureHealth?
    private var status: Status = .recording
    private var firstStreamError: String?
    private var restartTask: Task<Void, Never>?
    private var nextRetry: ContinuousClock.Instant = .now
    private var restartFailures = 0

    /// Pending debounced restart after an audio route change.
    private var routeSettleTask: Task<Void, Never>?
    private var routeListenerBlock: AudioObjectPropertyListenerBlock?

    private var result: Result<Void, CaptureError>?
    private var isRecording = false

    // MARK: - Init

    public init(
        watchdogInterval: TimeInterval = 15,
        microphoneDeviceID: String? = nil,
        audioSource: BatchPipeline.AudioSource = .merged,
        autoStopOnQuiet: Bool = false,
        onStatus: (@Sendable (Status) -> Void)? = nil,
        onQuietStop: (@Sendable () -> Void)? = nil,
        onUnrecoverableFailure: (@Sendable (CaptureError) -> Void)? = nil
    ) {
        self.watchdogInterval = watchdogInterval
        self.microphoneDeviceID = microphoneDeviceID
        self.audioSource = audioSource
        self.autoStopOnQuiet = autoStopOnQuiet
        self.onStatus = onStatus
        self.onQuietStop = onQuietStop
        self.onUnrecoverableFailure = onUnrecoverableFailure
    }

    // MARK: - Public API

    /// Start recording into `store`'s session directory for `session`.
    ///
    /// Creates `raw-system.wav` and `raw-mic.wav` immediately so partial recordings
    /// survive a crash. Resolves the main display via `SCShareableContent`.
    public func start(session: Session, store: SessionStore) async throws {
        try await begin(sessionID: session.id, store: store, resume: false)
    }

    public func resume(sessionID: String, store: SessionStore) async throws {
        try await begin(sessionID: sessionID, store: store, resume: true)
    }

    private func begin(sessionID id: String, store: SessionStore, resume: Bool) async throws {
        guard captureLease == nil else { throw CaptureError.sessionInUse }

        guard let lease = try CaptureLease(directory: store.directory(for: id)) else { throw CaptureError.sessionInUse }
        captureLease = lease
        defer {
            if !isRecording, captureLease === lease {
                writers.activate(nil)
                writers.close()
                acceptingStreamID = nil
                bridge = nil
                stream = nil
                captureLease = nil
                captureID = nil
                sessionID = nil
                self.store = nil
            }
        }
        var active = try store.load(id: id)
        let systemName: String
        let micName: String
        if resume {
            let part = try store.beginContinuation(active)
            systemName = part.system
            micName = part.mic
        } else {
            guard active.captureStatus == nil, active.completedStages.isEmpty, active.lastExport == nil else {
                throw CaptureError.captureAlreadySaved
            }
            active.captureStatus = .recording
            try store.write(active)
            systemName = active.systemAudioFile
            micName = active.micAudioFile
        }
        restartFailures = 0
        firstStreamError = nil
        captureID = UUID()
        result = nil
        status = .recording
        nextRetry = .now
        self.sessionID = id
        self.store = store

        let systemURL = store.artifactURL(for: id, named: systemName)
        let micURL = store.artifactURL(for: id, named: micName)
        do {
            try await openStream(system: systemURL, mic: micURL)
        } catch {
            // Opening or starting the capture can fail after a continuation was staged.
            // Settle it as interrupted, including any data received before the failure.
            if resume || stream != nil {
                let underlying = (error as? CaptureError) ?? .streamStartFailed(underlying: error)
                try finalize(reason: underlying).get()
            }
            throw error
        }
        log.notice("capture started: session=\(id, privacy: .public)")
    }

    private func openStream(system systemURL: URL, mic micURL: URL) async throws {
        let sysWriter = AudioFileWriter(url: systemURL)
        let mWriter = AudioFileWriter(url: micURL)
        try sysWriter.open()
        try mWriter.open()
        writers.install(system: sysWriter, microphone: mWriter)

        // Shareable-content discovery can take time. Anchor the audio immediately before
        // starting the stream so startup latency doesn't become part of this recording.
        let streamContent = try await captureFilter()
        let bridge = StreamBridge(recorder: self, writers: writers, origin: CMClock.hostTimeClock.time)
        self.bridge = bridge
        writers.activate(bridge.id)
        acceptingStreamID = bridge.id

        let stream = buildStream(filter: streamContent, delegate: bridge)

        do {
            // Register a (discarded) screen output as well: the config carries a minimal
            // video track, and with no `.screen` consumer SCStream floods the log with
            // "stream output NOT found. Dropping frame" for every frame.
            try Self.addOutputs(to: stream, bridge: bridge)
            self.stream = stream
            try await stream.startCapture()
        } catch {
            // The caller handles the new continuation if ScreenCaptureKit started any writes.
            throw CaptureError.streamStartFailed(underlying: error)
        }

        self.stream = stream
        isRecording = true
        if let failure = writers.writeFailure {
            try finalize(reason: failure).get()
            throw failure
        }

        health = CaptureHealth(startedAt: .now, deliveryTimeout: .seconds(watchdogInterval),
                               autoStop: autoStopOnQuiet, audioSource: audioSource)
        startWatchdog()
        startRouteListener()
    }

    /// Stop recording, flush WAVs, and mark the capture stage complete in `session.json`.
    public func stop() async throws {
        if isRecording { try finalize(reason: nil).get() }
        else { try result?.get() }
    }

    public func keepRecording() {
        guard isRecording, status == .quiet else { return }
        health?.keepRecording(at: .now)
        setStatus(.recording)
    }

    /// Close and check the WAVs while the session lease is still held. Retiring the stream
    /// generation fences off late callbacks. ScreenCaptureKit teardown can finish on its own.
    @discardableResult
    private func finalize(reason: CaptureError?) -> Result<Void, CaptureError> {
        if let result { return result }
        log.notice("capture stopping")
        isRecording = false
        stopRouteListener()
        watchdogTask?.cancel()
        watchdogTask = nil
        restartTask?.cancel()
        restartTask = nil
        acceptingStreamID = nil
        writers.activate(nil)
        let retiredStream = stream
        let retiredBridge = bridge
        stream = nil
        bridge = nil
        if let retiredStream {
            Task { await stopRetiredStream(retiredStream, retaining: retiredBridge) }
        }

        let failure = writers.close() ?? reason
        let outcome = Result<Void, CaptureError>(catching: { () throws(CaptureError) in
            guard let id = sessionID, let store else { return }
            let usable: Bool
            do {
                usable = try store.finishCapture(id: id, interrupted: failure != nil)
            } catch {
                log.error("could not finalize session: \(error.localizedDescription, privacy: .public)")
                throw .finalizationFailed(underlying: error)
            }
            if let failure { throw failure }
            guard usable else { throw .noRecordedAudio }
        })
        result = outcome
        captureLease = nil
        captureID = nil
        sessionID = nil
        store = nil
        return outcome
    }

    private func stopRetiredStream(_ stream: SCStream, retaining bridge: StreamBridge?) async {
        try? await stream.stopCapture()
        withExtendedLifetime(bridge) {}
    }

    func writerFailed(_ error: CaptureError, source: UUID) {
        guard acceptingStreamID == source, isRecording else { return }
        finishAutomatically(reason: error)
    }

    func didWrite(_ channel: WriterState.Channel, at time: ContinuousClock.Instant, active: Bool, source: UUID) {
        guard acceptingStreamID == source, isRecording else { return }
        health?.receive(channel, at: time, active: active)
        if let health, health.lossBegan == nil {
            firstStreamError = nil
            restartFailures = 0
            if !health.warned { setStatus(.recording) }
        }
    }

    func streamDidStop(with error: Error, at time: ContinuousClock.Instant, source: UUID) {
        guard acceptingStreamID == source, isRecording else { return }
        let underlying = error as NSError
        let detail = "\(underlying.domain) (\(underlying.code)): \(underlying.localizedDescription)"
        firstStreamError = firstStreamError ?? detail
        log.error("stream stopped: \(detail, privacy: .public)")
        health?.loseCapture(at: time)
        setStatus(.reconnecting)
        acceptingStreamID = nil
        writers.activate(nil)
        requestRestart(reason: "stream stopped")
    }

    // MARK: - Private helpers

    private func captureFilter() async throws -> SCContentFilter {
        // Verify TCC permissions by attempting to list shareable content.
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch let error as SCStreamError where error.code == .userDeclined {
            throw CaptureError.screenCapturePermissionDenied
        } catch {
            throw CaptureError.streamStartFailed(underlying: error)
        }
        guard let display = content.displays.first else {
            throw CaptureError.noShareableDisplay
        }

        return SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
    }

    private func buildStream(filter: SCContentFilter, delegate: SCStreamDelegate) -> SCStream {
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

    private static func addOutputs(to stream: SCStream, bridge: StreamBridge) throws {
        try stream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: nil)
        try stream.addStreamOutput(bridge, type: .audio, sampleHandlerQueue: nil)
        try stream.addStreamOutput(bridge, type: .microphone, sampleHandlerQueue: nil)
    }

    // MARK: - Watchdog

    private func startWatchdog() {
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                await self?.checkWatchdog()
            }
        }
    }

    private func checkWatchdog() {
        guard isRecording else { return }
        if let failure = writers.writeFailure {
            finishAutomatically(reason: failure)
            return
        }
        switch health?.check(at: .now) {
        case .reconnect:
            setStatus(.reconnecting)
            requestRestart(reason: "no current audio buffers")
        case .interrupted:
            finishAutomatically(reason: .streamStalledUnrecoverable(detail: firstStreamError))
        case .remind:
            setStatus(.quiet)
        case .stopForQuiet:
            finishAutomatically(reason: nil)
        case nil:
            break
        }
    }

    private func setStatus(_ status: Status) {
        guard self.status != status else { return }
        self.status = status
        onStatus?(status)
    }

    private func finishAutomatically(reason: CaptureError?) {
        switch finalize(reason: reason) {
        case .success: onQuietStop?()
        case .failure(let error): onUnrecoverableFailure?(error)
        }
    }

    private func requestRestart(reason: String, routeChanged: Bool = false) {
        guard restartTask == nil, let captureID else { return }
        guard (routeChanged && health?.lossBegan == nil) || ContinuousClock.now >= nextRetry else { return }
        nextRetry = ContinuousClock.now.advanced(by: .seconds(watchdogInterval))
        restartTask = Task {
            await attemptRestart(reason: reason, captureID: captureID)
        }
    }

    /// Keep the WAVs and the original clock across stream replacements. The watchdog runs
    /// independently because enumeration, stop and start are all framework calls that may hang.
    private func attemptRestart(reason: String, captureID: UUID) async {
        guard self.captureID == captureID else { return }
        defer { if self.captureID == captureID { restartTask = nil } }
        guard isRecording, let origin = bridge?.origin else { return }
        if health?.lossBegan == nil { health?.loseCapture(at: .now) }
        setStatus(.reconnecting)
        acceptingStreamID = nil
        writers.activate(nil)
        bridge = nil
        if let old = stream {
            stream = nil
            try? await old.stopCapture()
        }

        // Bluetooth audio units can need time to release the old route.
        let backoff = min(0.5 * Double(restartFailures + 1), 3.0)
        log.notice("restart: \(reason, privacy: .public) — backoff \(backoff, format: .fixed(precision: 1))s")
        do { try await Task.sleep(for: .seconds(backoff)) } catch { return }
        guard isRecording, self.captureID == captureID else { return }

        let replacement = StreamBridge(recorder: self, writers: writers, origin: origin)
        bridge = replacement
        do {
            let filter = try await captureFilter()
            guard isRecording, self.captureID == captureID else { return }
            let newStream = buildStream(filter: filter, delegate: replacement)
            try Self.addOutputs(to: newStream, bridge: replacement)
            writers.activate(replacement.id)
            acceptingStreamID = replacement.id
            stream = newStream
            try await newStream.startCapture()
            guard isRecording, self.captureID == captureID else {
                try? await newStream.stopCapture()
                return
            }
            log.notice("replacement stream started; waiting for audio")
        } catch {
            guard isRecording, self.captureID == captureID else { return }
            acceptingStreamID = nil
            writers.activate(nil)
            restartFailures += 1
            log.error("restart failed (attempt \(self.restartFailures)): \(String(reflecting: error), privacy: .public)")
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
            await self?.requestRestart(reason: "audio route changed", routeChanged: true)
        }
    }
}
