import Accelerate
import Foundation
import MLX

/// Audio fingerprints for voice commands (Operator Dev). Speech recognition wrote the maintainer's
/// "Conn" as "Korn", "Come", "Khan", "Kong"… and never as Conn (0 of 40 calibration takes), so
/// commands are also matched sound against sound: each calibration take is kept as a print, the
/// Whisper encoder's frames over its speech, and a command recording is compared with every print by
/// dynamic time warping. On the maintainer's takes (leave one out):
/// 77 of 80 commands found their target and none another, at a distance limit of 0.28 with the 5 s
/// window (React's `printLimit`); of 20 plain words, only 5 near sound-alikes ("Cloud", "Gone",
/// "Korn") came closer.
enum CommandPrints {
    /// One print: `count` frames of `dim` values, each frame of unit length.
    struct Print {
        let frames: [Float]
        let count: Int
        let dim: Int
    }

    /// From the first to the last window louder than a tenth of the loudest one, in encoder frames
    /// (`frameSamples`: 320 = 20 ms for Whisper, 1280 = 80 ms for Cohere 2.0).
    static func speechSpan(_ samples: [Float], frameSamples: Int = 320) -> Range<Int> {
        let window = frameSamples
        guard samples.count > window else { return 0..<0 }
        var energy: [Float] = []
        var i = 0
        while i + window <= samples.count {
            var sum: Float = 0
            for s in samples[i..<(i + window)] { sum += s * s }
            energy.append((sum / Float(window)).squareRoot())
            i += window
        }
        guard let loudest = energy.max(), loudest > 0,
              let first = energy.firstIndex(where: { $0 > loudest * 0.1 }),
              let last = energy.lastIndex(where: { $0 > loudest * 0.1 }) else { return 0..<0 }
        return first..<(last + 1)
    }

    /// The encoder's frames over the speech (two frames of margin each side), as the Python test.
    /// The encoder's window: the recording padded to this many seconds (at least its own length,
    /// whole seconds, at most Whisper's 30). OPERATOR_PRINT_WINDOW sets it for measurements. 5 s instead
    /// of 30 s (the delay was noticeable): 33 ms instead of 200 ms per print, the
    /// same 77/80 commands right and none wrong at a limit of 0.28 (React's `printLimit`).
    nonisolated(unsafe) static var windowSeconds = Int(ProcessInfo.processInfo.environment["OPERATOR_PRINT_WINDOW"] ?? "") ?? 5

    static func fingerprint(_ samples: [Float], encoder: AudioEncoder) -> Print? {
        let clipped = Array(samples.prefix(Mel.nSamples))
        let span = speechSpan(clipped)
        guard !span.isEmpty else { return nil }
        let seconds = min(30, max(windowSeconds, (clipped.count + 15999) / 16000))
        let size = seconds * 16000
        let padded = clipped + [Float](repeating: 0, count: size - clipped.count)
        let mel = Mel.logMel(padded, nMels: encoder.nMels, padding: 0)[0..<(size / Mel.hop)]
        let encoded = encoder(mel.asType(.float16).expandedDimensions(axis: 0))[0]
        let start = max(span.lowerBound - 2, 0), end = min(span.upperBound + 2, encoded.dim(0))
        var frames = encoded[start..<end].asType(.float32)
        frames = frames / (MLX.sqrt(MLX.sum(frames * frames, axis: 1, keepDims: true)) + 1e-8)
        eval(frames)
        return Print(frames: frames.asArray(Float.self), count: end - start, dim: encoded.dim(1))
    }

    /// Acoustic fingerprint using Cohere Transcribe 2's encoder (80 ms frames, variable length).
    static func fingerprint(_ samples: [Float], cohere: any CohereSpeech) -> Print? {
        let clipped = Array(samples.prefix(Mel.nSamples))
        let span = speechSpan(clipped, frameSamples: 1280)
        guard !span.isEmpty else { return nil }
        guard let encoded = cohere.encodeFrames(clipped), encoded.dim(0) > 0 else { return nil }
        let start = max(span.lowerBound - 1, 0), end = min(span.upperBound + 1, encoded.dim(0))
        guard start < end else { return nil }
        var frames = encoded[start..<end].asType(.float32)
        frames = frames / (MLX.sqrt(MLX.sum(frames * frames, axis: 1, keepDims: true)) + 1e-8)
        eval(frames)
        return Print(frames: frames.asArray(Float.self), count: end - start, dim: encoded.dim(1))
    }

    // MARK: Storage: <data>/command-prints/<target folder>/<take>.print (Float16, owner-only)

    /// v3 stores Cohere frames with their width (1280 for full, 768 for Nano).
    static func directory(_ data: URL) -> URL { data.appendingPathComponent("command-prints/v3", isDirectory: true) }

    static func safe(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 120 && !name.hasPrefix(".")
            && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) }
    }

    static func save(_ print: Print, data: URL, folder: String, id: String) throws {
        guard safe(folder), safe(id) else { throw WorkerError("Invalid command print folder.") }
        let dir = directory(data).appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var bytes = Data()
        for n in [UInt32(print.count), UInt32(print.dim)] { var v = n.littleEndian; withUnsafeBytes(of: &v) { bytes.append(contentsOf: $0) } }
        for value in print.frames { var v = Float16(value).bitPattern.littleEndian; withUnsafeBytes(of: &v) { bytes.append(contentsOf: $0) } }
        let path = dir.appendingPathComponent(id + ".print")
        try bytes.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    static func read(_ url: URL) -> Print? {
        guard let bytes = try? Data(contentsOf: url), bytes.count >= 8 else { return nil }
        let words = bytes.withUnsafeBytes { raw in (0..<2).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self).littleEndian } }
        let count = Int(words[0]), dim = Int(words[1])
        guard count > 0, dim > 0, bytes.count == 8 + count * dim * 2 else { return nil }
        let frames = bytes.withUnsafeBytes { raw in
            (0..<(count * dim)).map { Float(Float16(bitPattern: raw.loadUnaligned(fromByteOffset: 8 + $0 * 2, as: UInt16.self).littleEndian)) }
        }
        return Print(frames: frames, count: count, dim: dim)
    }

    /// Residency only needs to know whether calibration has saved a print; expand its
    /// Float16 frames on the first command that actually compares them.
    static func hasStoredPrints(_ data: URL) -> Bool {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: directory(data), includingPropertiesForKeys: nil)) ?? []
        return folders.contains { folder in
            guard safe(folder.lastPathComponent) else { return false }
            let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.contains { $0.hasSuffix(".print") }
        }
    }

    /// Every stored print, by target folder.
    static func all(_ data: URL) -> [String: [Print]] {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: directory(data), includingPropertiesForKeys: nil) else { return [:] }
        var out: [String: [Print]] = [:]
        for folder in folders where safe(folder.lastPathComponent) {
            let prints = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "print" }.sorted { $0.path < $1.path }.compactMap(read)
            if !prints.isEmpty { out[folder.lastPathComponent] = prints }
        }
        return out
    }

    // MARK: Matching

    /// 1 − cosine between every frame of `a` and every frame of `b` (frames are unit length).
    /// Accelerate, not MLX: matching runs one print per core, and the matrices are small.
    private static func cost(_ a: Print, _ b: Print) -> [Float] {
        var c = [Float](repeating: 0, count: a.count * b.count)
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, Int32(a.count), Int32(b.count), Int32(a.dim),
                    -1, a.frames, Int32(a.dim), b.frames, Int32(b.dim), 0, &c, Int32(b.count))
        for i in c.indices { c[i] += 1 }
        return c
    }

    /// Whole against whole: the path cost over the path's two lengths.
    static func full(_ c: [Float], _ n: Int, _ m: Int) -> Float {
        var d = [Float](repeating: .infinity, count: (n + 1) * (m + 1))
        d[0] = 0
        for i in 1...n {
            for j in 1...m {
                d[i * (m + 1) + j] = c[(i - 1) * m + j - 1] + min(d[(i - 1) * (m + 1) + j], d[i * (m + 1) + j - 1], d[(i - 1) * (m + 1) + j - 1])
            }
        }
        return d[n * (m + 1) + m] / Float(n + m)
    }

    /// The `n` frames matched anywhere inside the `m` (free start and end there): the best path's
    /// mean step cost. "Conn" inside "Switch to Conn".
    static func inside(_ c: [Float], _ n: Int, _ m: Int) -> Float {
        var d = [Float](repeating: .infinity, count: (n + 1) * (m + 1))
        var length = [Float](repeating: 0, count: (n + 1) * (m + 1))
        for j in 0...m { d[j] = 0 }
        for i in 1...n {
            for j in 1...m {
                let up = (i - 1) * (m + 1) + j, left = i * (m + 1) + j - 1, diagonal = (i - 1) * (m + 1) + j - 1
                var from = up
                if d[left] < d[from] { from = left }
                if d[diagonal] < d[from] { from = diagonal }
                d[i * (m + 1) + j] = c[(i - 1) * m + j - 1] + d[from]
                length[i * (m + 1) + j] = length[from] + 1
            }
        }
        var best = Float.infinity
        for j in 1...m { best = min(best, d[n * (m + 1) + j] / max(length[n * (m + 1) + j], 1)) }
        return best
    }

    /// The lower of whole-against-whole and the shorter print inside the longer one.
    static func distance(_ a: Print, _ b: Print) -> Float {
        // The cache can contain both Cohere models. Exclude incompatible prints
        // from the ranking before passing either matrix to Accelerate.
        guard a.dim == b.dim else { return .infinity }
        let c = cost(a, b)
        let whole = full(c, a.count, b.count)
        if a.count <= b.count { return min(whole, inside(c, a.count, b.count)) }
        return min(whole, inside(cost(b, a), b.count, a.count))
    }

    struct Match { let target: String; let distance: Float; let runnerUp: Float? }

    /// The target whose 3 closest prints are closest on average, with the next target's distance.
    static func match(_ query: Print, _ prints: [String: [Print]], skip: (String, Int)? = nil) -> Match? {
        var scores: [(String, Float)] = []
        for (target, list) in prints {
            // One print per core: the dynamic time warping is the slow part.
            var all = [Float](repeating: .infinity, count: list.count)
            all.withUnsafeMutableBufferPointer { out in
                let buffer = out
                DispatchQueue.concurrentPerform(iterations: list.count) { k in
                    if !(skip?.0 == target && skip?.1 == k) { buffer[k] = distance(query, list[k]) }
                }
            }
            let distances = all.filter { $0.isFinite }
            guard !distances.isEmpty else { continue }
            let closest = distances.sorted().prefix(3)
            scores.append((target, closest.reduce(0, +) / Float(closest.count)))
        }
        scores.sort { $0.1 < $1.1 }
        guard let best = scores.first else { return nil }
        return Match(target: best.0, distance: best.1, runnerUp: scores.count > 1 ? scores[1].1 : nil)
    }
}
