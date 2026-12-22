import Foundation
import MLX

/// Log-mel spectrogram, op for op like mlx_audio.stt.models.whisper.audio.
enum Mel {
    static let sampleRate = 16000
    static let nFFT = 400
    static let hop = 160
    static let nSamples = 480_000
    static let nFrames = 3000

    nonisolated(unsafe) private static var filterCache: [Int: MLXArray] = [:]

    /// mlx_audio.dsp.mel_filters(16000, 400, n, norm="slaney", mel_scale=None) -> (n_mels, 201).
    static func filters(nMels: Int) -> MLXArray {
        if let f = filterCache[nMels] { return f }
        let fSp = 200.0 / 3
        let minLogHz = 1000.0
        let minLogMel = minLogHz / fSp
        let logstep = log(6.4) / 27.0
        func hzToMel(_ f: Double) -> Double {
            f >= minLogHz ? minLogMel + log(f / minLogHz) / logstep : f / fSp
        }
        let nFreqs = nFFT / 2 + 1
        let allFreqs = MLX.linspace(0.0, Double(sampleRate / 2), count: nFreqs, dtype: .float32)
        let mPts = MLX.linspace(hzToMel(0), hzToMel(Double(sampleRate) / 2), count: nMels + 2, dtype: .float32)
        let linear = mPts * Float(fSp)
        let logPart = Float(minLogHz) * MLX.exp(Float(logstep) * (mPts - Float(minLogMel)))
        let fPts = MLX.which(mPts .>= Float(minLogMel), logPart, linear)
        let fDiff = fPts[1...] - fPts[..<(-1)]
        let slopes = fPts.expandedDimensions(axis: 0) - allFreqs.expandedDimensions(axis: 1)
        let down = (-slopes[0..., ..<(-2)]) / fDiff[..<(-1)]
        let up = slopes[0..., 2...] / fDiff[1...]
        var bank = MLX.maximum(MLX.zeros(like: down), MLX.minimum(down, up))
        let enorm = 2.0 / (fPts[2..<(nMels + 2)] - fPts[..<nMels])
        bank = bank * enorm.expandedDimensions(axis: 0)
        let result = bank.transposed(1, 0)
        eval(result)
        filterCache[nMels] = result
        return result
    }

    nonisolated(unsafe) private static var window: MLXArray = {
        MLXArray((0..<400).map { n in Float(0.5 * (1 - cos(2 * Double.pi * Double(n) / 400))) })
    }()

    /// `log_mel_spectrogram(audio, n_mels, padding=N_SAMPLES)`: (frames, n_mels) float32.
    static func logMel(_ samples: [Float], nMels: Int, padding: Int = nSamples) -> MLXArray {
        var x = MLXArray(samples)
        if padding > 0 { x = MLX.padded(x, widths: [.init((0, padding))]) }
        // stft(center=True, reflect)
        let n = x.dim(0)
        let pad = nFFT / 2
        let prefix = x[1..<(pad + 1)][.stride(by: -1)]
        let suffix = x[(n - pad - 1)..<(n - 1)][.stride(by: -1)]
        x = MLX.concatenated([prefix, x, suffix])
        let numFrames = 1 + (x.dim(0) - nFFT) / hop
        let frames = MLX.asStrided(x, [numFrames, nFFT], strides: [hop, 1])
        let freqs = MLX.rfft(frames * window)
        let magnitudes = MLX.square(MLX.abs(freqs[..<(-1), 0...]))
        let melSpec = MLX.matmul(magnitudes, filters(nMels: nMels).T)
        var logSpec = MLX.log10(MLX.maximum(melSpec, Float(1e-10)))
        logSpec = MLX.maximum(logSpec, logSpec.max() - 8.0)
        return (logSpec + 4.0) / 4.0
    }
}
