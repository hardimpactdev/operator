import CohereMetal
import Foundation
import MLX

/// Cohere Transcribe on this Mac. `CohereTranscriber` runs it on MLX. `MetalCohere` runs the Full model on
/// the CohereMetal engine. The worker holds one of them: never both sets of weights.
protocol CohereSpeech: AnyObject {
    /// Nil only when `interrupted` stopped the pass.
    func transcribe(_ audio: [Float], language: String, draft: [[Int]], interrupted: () -> Bool) throws -> CohereTranscriber.Result?
    /// The encoder's 80 ms frames, for command prints.
    func encodeFrames(_ samples: [Float]) -> MLXArray?
}

extension CohereTranscriber: CohereSpeech {}

/// Which engine runs Cohere Transcribe Full. MLX unless the opt-in asks for Metal.
enum CohereBackend: String {
    case mlx, metal

    static let kernels = "cohere-kernels.metallib"
    /// `OPERATOR_COHERE_BACKEND=metal|mlx` decides when it is set. Otherwise `load`'s `cohereBackend`
    /// field does (Settings → General).
    static let forced = ProcessInfo.processInfo.environment["OPERATOR_COHERE_BACKEND"].flatMap(CohereBackend.init)

    static func requested(_ field: Any?) -> CohereBackend { forced ?? (field as? String).flatMap(CohereBackend.init) ?? .mlx }
}

final class MetalCohere: CohereSpeech {
    let engine: Engine
    private let revision: String

    /// Throws when the Metal engine cannot run this model here: Nano, no kernels beside the worker,
    /// or weights that are not the 8-bit Full safetensors. The worker then loads MLX.
    init(key: String, directory: URL) throws {
        guard key == SpeechRouting.cohere else { throw WorkerError("the Metal engine runs Cohere Transcribe 2 Full only") }
        var options = Engine.Options()
        options.metallib = executableDirectory().appendingPathComponent(CohereBackend.kernels)
        do { engine = try Engine(folder: directory, options: options) } catch { throw WorkerError(error.localizedDescription) }
        revision = directory.lastPathComponent
    }

    func transcribe(_ audio: [Float], language: String, draft: [[Int]], interrupted: () -> Bool) throws -> CohereTranscriber.Result? {
        guard let result = try engine.transcribe(audio, language: language, draft: draft, interrupted: interrupted) else { return nil }
        for (ids, range) in zip(result.tokenIDs, result.ranges) {
            ReviewTrace.record("cohereChunk", ["model": "cohere-transcribe", "revision": revision, "location": "local", "engine": CohereBackend.metal.rawValue,
                "output": engine.model.tokenizer.decode(ids), "language": language, "relativeStartSample": range.lowerBound,
                "relativeEndSample": range.upperBound, "outputMeaning": "exact decoded chunk before trim and joining",
                "audioRange": "relative to this call; absolute live-window offset unavailable"])
        }
        return CohereTranscriber.Result(text: result.text, encodeSeconds: result.timing.gpu, decodeSeconds: max(0, result.timing.wall - result.timing.gpu),
                                        tokens: result.tokenIDs.reduce(0) { $0 + $1.count }, chunks: result.tokenIDs.count, tokenIDs: result.tokenIDs,
                                        verified: result.verified, guarded: result.guarded, accepted: result.accepted)
    }

    func encodeFrames(_ samples: [Float]) -> MLXArray? {
        guard let frames = try? engine.encodeFrames(samples), frames.count > 0 else { return nil }
        return MLXArray(frames.values, [frames.count, frames.values.count / frames.count])
    }
}
