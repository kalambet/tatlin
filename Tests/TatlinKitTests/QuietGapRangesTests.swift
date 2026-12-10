import Testing
@testable import TatlinKit

struct QuietGapRangesTests {
    private let rate = 16_000

    @Test func longQuietGapsPreserveSourceOffsets() throws {
        let silence = [Float](repeating: 0, count: 2 * rate)
        let signal = [Float](repeating: 0.01, count: rate)
        let samples = silence + signal + silence + signal + silence
        #expect(try QuietGapRanges.make(samples: samples, sampleRate: rate) == [25_600..<54_400, 73_600..<102_400])
    }

    @Test func shortPausesKeepFullDecode() throws {
        let signal = [Float](repeating: 0.005, count: rate)
        let quiet = [Float](repeating: 0.000_01, count: rate)
        let samples = quiet + signal + quiet + signal + quiet
        #expect(try QuietGapRanges.make(samples: samples, sampleRate: rate) == [0..<samples.count])
    }

    @Test func quietSpeechCanStillReachDecoder() throws {
        let quiet = [Float](repeating: 0.000_5, count: rate)
        #expect(try QuietGapRanges.make(samples: quiet, sampleRate: rate) == [0..<quiet.count])
        let silence = [Float](repeating: 0, count: rate)
        #expect(try QuietGapRanges.make(samples: silence, sampleRate: rate).isEmpty)
    }
}
