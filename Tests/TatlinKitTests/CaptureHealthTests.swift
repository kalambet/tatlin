import Testing
@testable import TatlinKit

@Suite("Capture health")
struct CaptureHealthTests {
    private let origin = ContinuousClock.now
    private func at(_ seconds: Int) -> ContinuousClock.Instant { origin.advanced(by: .seconds(seconds)) }

    private func health(autoStop: Bool = false, source: BatchPipeline.AudioSource = .merged) -> CaptureHealth {
        CaptureHealth(startedAt: origin, deliveryTimeout: .seconds(15), autoStop: autoStop, audioSource: source)
    }

    @Test("Missing buffers stop capture at 90 seconds across failed restarts")
    func lossDeadline() {
        var state = health()
        #expect(state.check(at: at(14)) == nil)
        #expect(state.check(at: at(15)) == .reconnect)
        state.loseCapture(at: at(30))
        state.loseCapture(at: at(60))
        #expect(state.check(at: at(89)) == .reconnect)
        state.receive(.microphone, at: at(90), active: false)
        #expect(state.check(at: at(90)) == .interrupted)
    }

    @Test("A fresh quiet buffer from even one selected channel recovers capture")
    func reconnect() {
        var state = health()
        state.loseCapture(at: at(10))
        state.receive(.microphone, at: at(9), active: true)
        #expect(state.check(at: at(10)) == .reconnect)
        state.receive(.microphone, at: at(99), active: false)
        #expect(state.check(at: at(100)) == nil)
        #expect(state.check(at: at(114)) == .reconnect)
        #expect(state.check(at: at(189)) == .interrupted)
    }

    @Test("Quiet input warns once by default, while an unselected channel cannot hide loss")
    func quietByDefault() {
        var state = health(source: .mic)
        for seconds in stride(from: 10, through: 480, by: 10) {
            state.receive(.microphone, at: at(seconds), active: false)
            state.receive(.system, at: at(seconds), active: true)
            #expect(state.check(at: at(seconds)) == (seconds == 300 ? .remind : nil))
        }
        state.receive(.system, at: at(495), active: true)
        #expect(state.check(at: at(495)) == .reconnect)
        #expect(state.check(at: at(570)) == .interrupted)
    }

    @Test("Keep Recording and either merged input reset the optional quiet stop")
    func quietStop() {
        var state = health(autoStop: true)
        for seconds in stride(from: 10, through: 1140, by: 10) {
            state.receive(.microphone, at: at(seconds), active: false)
            if seconds == 410 { state.keepRecording(at: at(seconds)) }
            if seconds == 720 { state.receive(.system, at: at(seconds), active: true) }
            let expected: CaptureHealth.Decision? = switch seconds {
            case 300, 710, 1020: .remind
            case 1140: .stopForQuiet
            default: nil
            }
            #expect(state.check(at: at(seconds)) == expected)
        }
    }
}
