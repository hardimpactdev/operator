import Foundation
import Testing
@testable import OperatorWhisper

/// Both encoders can produce identical leading values. A truncated comparison
/// would give a perfect match for a command calibrated on the wrong model.
private func sample(width: Int) -> CommandPrints.Print {
    var frame = [Float](repeating: 0, count: width)
    frame[0] = 1
    return .init(frames: frame, count: 1, dim: width)
}

@Test func ignoreFullCalibrationAfterSwitchingToNano() {
    let full = sample(width: 1280)
    let nano = sample(width: 768)
    #expect(CommandPrints.match(nano, ["full": [full]]) == nil)
}

@Test func switchingModelsPreservesCompatibleCalibrations() throws {
    let data = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: data) }
    let full = sample(width: 1280)
    let nano = sample(width: 768)
    try CommandPrints.save(full, data: data, folder: "full", id: "first")
    try CommandPrints.save(nano, data: data, folder: "nano", id: "second")
    let prints = CommandPrints.all(data)
    for (query, target) in [(full, "full"), (nano, "nano"), (full, "full")] {
        let match = try #require(CommandPrints.match(query, prints))
        #expect(match.target == target)
        #expect(match.distance == 0)
        #expect(match.runnerUp == nil)
    }
    #expect(CommandPrints.match(full, ["nano": [nano]]) == nil)
    #expect(CommandPrints.match(nano, ["mixed": [full, nano]], skip: ("mixed", 1)) == nil)
}
