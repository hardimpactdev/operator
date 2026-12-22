import CoreML
import Foundation

/// One CPU model per helper. Each recording or worker slice owns its recurrent state.
final class SileroPredictor: @unchecked Sendable {
    static let chunk = 4096
    static let context = 64
    static var bundledURL: URL {
        URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
            .appendingPathComponent("silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc")
    }

    final class State {
        let audio: MLMultiArray
        var hidden: MLMultiArray
        var cell: MLMultiArray

        init() throws {
            audio = try MLMultiArray(shape: [1, NSNumber(value: chunk + context)], dataType: .float32)
            hidden = try MLMultiArray(shape: [1, 128], dataType: .float32)
            cell = try MLMultiArray(shape: [1, 128], dataType: .float32)
            for array in [hidden, cell] {
                array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
                    buffer.update(repeating: 0)
                }
            }
        }
    }

    private let model: MLModel
    private let lock = NSLock()
    init(url: URL) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: url, configuration: configuration)
    }

    func probability(state: State, fill: (UnsafeMutableBufferPointer<Float>) -> Void) throws -> Float {
        try autoreleasepool {
            state.audio.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in fill(buffer) }
            let input = try MLDictionaryFeatureProvider(dictionary: [
                "audio_input": state.audio, "hidden_state": state.hidden, "cell_state": state.cell
            ])
            lock.lock(); defer { lock.unlock() }
            let output = try model.prediction(from: input)
            func array(_ name: String) throws -> MLMultiArray {
                guard let key = output.featureNames.first(where: { $0.contains(name) }),
                      let value = output.featureValue(for: key)?.multiArrayValue else {
                    throw NSError(domain: "Operator.SileroPredictor", code: 1)
                }
                return value
            }
            state.hidden = try array("new_hidden_state")
            state.cell = try array("new_cell_state")
            return try array("vad_output")[0].floatValue
        }
    }
}
