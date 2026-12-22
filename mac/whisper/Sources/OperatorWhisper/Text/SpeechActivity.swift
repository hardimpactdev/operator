import Foundation

/// Port of the former Python worker's speech_activity.py: skip Whisper on audio without speech. Frames count as
/// speech when they are more than 3x above the clip's own noise floor (10th percentile of
/// 20 ms frame levels, at least -60 dBFS); at least 0.15 s of them is speech.
/// The arithmetic follows numpy's exactly (pairwise summation for the mean, numpy's
/// linear percentile), so both engines make the same decision at the threshold.
enum SpeechActivity {
    static let frame = 320
    static let minimumLevel = 0.001
    static let floorRatio = 3.0
    static let minimumSpeech = 0.15

    /// numpy's pairwise summation of float64 (`DOUBLE_pairwise_sum`).
    static func pairwiseSum(_ a: UnsafeBufferPointer<Double>) -> Double {
        let n = a.count
        if n < 8 {
            var res = 0.0
            for x in a { res += x }
            return res
        }
        if n <= 128 {
            var r = (a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7])
            var i = 8
            while i < n - (n % 8) {
                r.0 += a[i]; r.1 += a[i + 1]; r.2 += a[i + 2]; r.3 += a[i + 3]
                r.4 += a[i + 4]; r.5 += a[i + 5]; r.6 += a[i + 6]; r.7 += a[i + 7]
                i += 8
            }
            var res = ((r.0 + r.1) + (r.2 + r.3)) + ((r.4 + r.5) + (r.6 + r.7))
            while i < n { res += a[i]; i += 1 }
            return res
        }
        var n2 = n / 2
        n2 -= n2 % 8
        return pairwiseSum(UnsafeBufferPointer(rebasing: a[0..<n2])) + pairwiseSum(UnsafeBufferPointer(rebasing: a[n2..<n]))
    }

    /// Frame RMS levels: `sqrt(mean(square(frames, dtype=float64), axis=1))`.
    static func levels(_ audio: [Float]) -> [Double] {
        let frames = audio.count / frame
        var levels = [Double](repeating: 0, count: frames)
        var squares = [Double](repeating: 0, count: frame)
        for f in 0..<frames {
            let base = f * frame
            for i in 0..<frame {
                let v = Double(audio[base + i])
                squares[i] = v * v
            }
            let sum = squares.withUnsafeBufferPointer { pairwiseSum($0) }
            levels[f] = (sum / Double(frame)).squareRoot()
        }
        return levels
    }

    /// `np.percentile(values, q)` with the default linear method.
    static func percentile(_ values: [Double], _ q: Double) -> Double {
        let sorted = values.sorted()
        let n = sorted.count
        let virtual = Double(n - 1) * (q / 100.0)
        var previous = virtual.rounded(.down)
        var next = previous + 1
        if virtual >= Double(n - 1) { previous = -1; next = -1 }
        if virtual < 0 { previous = 0; next = 0 }
        let gamma = virtual - previous
        let a = sorted[previous < 0 ? n - 1 : Int(previous)]
        let b = sorted[next < 0 ? n - 1 : Int(next)]
        let diff = b - a
        return gamma >= 0.5 ? b - diff * (1 - gamma) : a + diff * gamma
    }

    static func speechSeconds(_ audio: [Float], rate: Int = 16000) -> Double {
        let levels = levels(audio)
        if levels.isEmpty { return 0 }
        let floor = percentile(levels, 10)
        let threshold = max(minimumLevel, floorRatio * floor)
        let count = levels.reduce(0) { $1 > threshold ? $0 + 1 : $0 }
        return Double(count * frame) / Double(rate)
    }

    /// Speech after sample `start`, against the whole recording's noise floor (a slice alone has a
    /// high floor in continuous speech and counts too little).
    static func speechSeconds(_ audio: [Float], after start: Int, rate: Int = 16000) -> Double {
        let levels = levels(audio)
        if levels.isEmpty { return 0 }
        let threshold = max(minimumLevel, floorRatio * percentile(levels, 10))
        let count = levels[min(levels.count, max(0, start / frame))...].reduce(0) { $1 > threshold ? $0 + 1 : $0 }
        return Double(count * frame) / Double(rate)
    }

    /// `speechSeconds(audio, after:)` for several starts, with the levels computed once.
    static func speechAfter(_ audio: [Float], rate: Int = 16000) -> (_ start: Int) -> Double {
        let levels = levels(audio)
        if levels.isEmpty { return { _ in 0 } }
        let threshold = max(minimumLevel, floorRatio * percentile(levels, 10))
        return { start in
            let count = levels[min(levels.count, max(0, start / frame))...].reduce(0) { $1 > threshold ? $0 + 1 : $0 }
            return Double(count * frame) / Double(rate)
        }
    }

    static func hasSpeech(_ audio: [Float], rate: Int = 16000) -> Bool {
        speechSeconds(audio, rate: rate) >= minimumSpeech
    }
}
