import Foundation

// Compiled with the production iPhone motion source, never a copied test implementation.
private struct Frame: Decodable {
    var now: Double
    var level: Float
    var bands: [Float]
    var phase: String
}
private struct Bar: Encodable { var height: Double; var opacity: Double }

@main struct VoiceMotionReference {
    static func main() throws {
        let frames = try JSONDecoder().decode([Frame].self, from: FileHandle.standardInput.readDataToEndOfFile())
        var motion = VoiceMotion()
        let output = frames.map { frame in
            let phase: VoiceMotion.Phase
            switch frame.phase {
            case "recording": phase = .recording
            case "processing": phase = .processing
            case "paused": phase = .paused
            default: preconditionFailure("Unknown phase")
            }
            return motion.step(now: frame.now, bands: frame.bands, level: frame.level, phase: phase)
                .map { Bar(height: $0.height, opacity: $0.opacity) }
        }
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(output))
    }
}
