import SwiftUI

/// Shared vector geometry for the app, keyboard and lock-screen waveform.
struct VoiceBarPath: Shape {
    var heights: [Double]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = Self.count(in: rect.size)
        for i in 0..<count {
            let height = Self.sample(heights, index: i, count: count)
            let bar = Self.rect(index: i, count: count, height: height, size: rect.size)
            path.addRoundedRect(in: bar, cornerSize: CGSize(width: bar.width / 2, height: bar.width / 2))
        }
        return path
    }

    /// Fit slim bars across the caller's padded width. Sample the same Mac motion
    /// across that row, so widening a control does not flatten or shift its taper.
    static func count(in size: CGSize) -> Int {
        max(1, Int((max(0, size.width) + VoiceMotion.gap) / (VoiceMotion.width + VoiceMotion.gap)))
    }

    static func sample(_ values: [Double], index: Int, count: Int) -> Double {
        guard !values.isEmpty else { return VoiceMotion.width }
        let position = count > 1 ? Double(index) / Double(count - 1) * Double(values.count - 1)
            : Double(values.count - 1) / 2
        let lower = Int(position)
        let upper = min(lower + 1, values.count - 1)
        return values[lower] + (values[upper] - values[lower]) * (position - Double(lower))
    }

    static func rect(index: Int, count: Int, height: Double, size: CGSize) -> CGRect {
        let scale = max(0, min(1, size.height / VoiceMotion.maxHeight))
        let width = min(max(0, size.width), VoiceMotion.width * scale)
        let height = height * scale
        let step = count > 1 ? (size.width - width) / Double(count - 1) : 0
        let x = count > 1 ? Double(index) * step : (size.width - width) / 2
        return CGRect(x: x, y: (size.height - height) / 2, width: width, height: height)
    }
}
