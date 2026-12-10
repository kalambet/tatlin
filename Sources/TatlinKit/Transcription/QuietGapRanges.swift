import Foundation

/// Selects decode ranges without compressing the recording timeline.
package enum QuietGapRanges {
    package static func make(samples: [Float], sampleRate: Int) throws -> [Range<Int>] {
        guard !samples.isEmpty else { return [] }
        let window = sampleRate / 20
        let minGap = 2 * sampleRate
        let context = sampleRate * 2 / 5
        let gateSquared = 0.000_001
        var hasSignal = false
        var ranges: [Range<Int>] = []

        for start in stride(from: 0, to: samples.count, by: window) {
            if start.isMultiple(of: window * 20) { try Task.checkCancellation() }
            let end = min(start + window, samples.count)
            var energy = 0.0
            for sample in samples[start..<end] {
                energy += Double(sample) * Double(sample)
            }
            if energy > 0 { hasSignal = true }
            guard energy >= gateSquared * Double(end - start) else { continue }
            if let last = ranges.last, start - last.upperBound < minGap {
                ranges[ranges.count - 1] = last.lowerBound..<end
            } else {
                ranges.append(start..<end)
            }
        }

        // Quiet input below the gate can still contain speech.
        guard !ranges.isEmpty else { return hasSignal ? [0..<samples.count] : [] }
        return ranges.enumerated().map { index, range in
            let keepLeading = index == 0 && range.lowerBound < minGap
            let keepTrailing = index == ranges.count - 1 && samples.count - range.upperBound < minGap
            let start = keepLeading ? 0 : range.lowerBound - context
            let end = keepTrailing ? samples.count : range.upperBound + context
            return start..<end
        }
    }
}
