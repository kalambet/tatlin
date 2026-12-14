/// Evaluates capture delivery and quiet independently on a monotonic timeline.
struct CaptureHealth {
    enum Decision: Equatable { case reconnect, interrupted, remind, stopForQuiet }
    private static let lossLimit: Duration = .seconds(90)

    private(set) var lossBegan: ContinuousClock.Instant?
    private(set) var warned = false
    private var lastDelivery: ContinuousClock.Instant
    private var quietSince: ContinuousClock.Instant
    private let deliveryTimeout: Duration
    private let autoStop: Bool
    private let audioSource: BatchPipeline.AudioSource

    init(startedAt: ContinuousClock.Instant, deliveryTimeout: Duration, autoStop: Bool,
         audioSource: BatchPipeline.AudioSource) {
        lastDelivery = startedAt
        quietSince = startedAt
        self.deliveryTimeout = deliveryTimeout
        self.autoStop = autoStop
        self.audioSource = audioSource
    }

    mutating func receive(_ channel: WriterState.Channel, at time: ContinuousClock.Instant, active: Bool) {
        guard audioSource == .merged
                || (audioSource == .mic && channel == .microphone)
                || (audioSource == .system && channel == .system) else { return }
        let lastHealthy = lossBegan ?? lastDelivery
        if time - lastHealthy >= Self.lossLimit {
            loseCapture(at: lastHealthy)
            return
        }
        guard lossBegan.map({ time >= $0 }) ?? true else { return }
        lastDelivery = max(lastDelivery, time)
        if active || lossBegan != nil { keepRecording(at: time) }
        lossBegan = nil
    }

    mutating func loseCapture(at time: ContinuousClock.Instant) {
        lossBegan = lossBegan ?? time
        warned = false
    }

    mutating func keepRecording(at time: ContinuousClock.Instant) {
        guard time >= quietSince else { return }
        quietSince = time
        warned = false
    }

    mutating func check(at time: ContinuousClock.Instant) -> Decision? {
        if lossBegan == nil, time - lastDelivery >= deliveryTimeout {
            loseCapture(at: lastDelivery)
        }
        if let lossBegan {
            return time - lossBegan >= Self.lossLimit ? .interrupted : .reconnect
        }
        let quiet = time - quietSince
        if !warned, quiet >= .seconds(300) {
            warned = true
            // Give the user the full grace period, even if the previous check was delayed.
            quietSince = time
            return .remind
        }
        if autoStop, warned, quiet >= .seconds(120) { return .stopForQuiet }
        return nil
    }
}
