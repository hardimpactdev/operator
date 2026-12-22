import Foundation
@main struct MechanicalParity {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let rules = try CleanupRules(contentsOf: root.appendingPathComponent("mac/whisper/Resources/cleanup_rules.json"))
        let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("server/engine/fixtures/mobile-mechanical.json"))) as! [[String: String]]
        for item in cases {
            let result = Cleanup.cleanTranscript(item["text"]!, language: item["language"]!, rules: rules)
            guard result == item["expected"]! else { fatalError("Mechanical parity fixture failed: \(item)") }
        }
        print("Mac mechanical shared fixtures: \(cases.count) passed")
    }
}
