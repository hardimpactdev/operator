#if DEBUG
import Foundation
import OperatorCore
import OperatorPlatform

/// Debug builds only: Set up's states for the demo (App/MacDemo.swift), after MacDemo's own events.
///
///   OPERATOR_UI_MEMORY=<GB>             this Mac's memory (8: the memory note, Qwen3.5 4B off)
///   OPERATOR_UI_PERMISSIONS=none        microphone and keyboard not allowed yet
///   OPERATOR_UI_DOWNLOAD=<percent>      the speech models' download at that point
///   OPERATOR_UI_CLEANUP=downloading|error  Qwen3.5 4B downloading (67 %) or failed
///   OPERATOR_UI_PRACTISED=1             a dictation arrived after Set up opened
@MainActor
enum SetupDemo {
    private static let environment = ProcessInfo.processInfo.environment

    static func configure(_ model: AppModel) {
        let c = model.coordinator
        func emit(_ type: String, _ engine: HelperEngine = .speech, _ fields: [String: HelperJSON] = [:]) {
            c.handle(HelperEvent(type, engine: engine, fields))
        }
        if environment["OPERATOR_UI_PERMISSIONS"] == "none" {
            emit("permissions", .native, ["microphone": false, "screenCapture": false])
            model.keyboardChanged(KeyboardStatus(accessibility: false, inputMonitoring: false, hotkey: false, secureInput: false))
        }
        if let percent = environment["OPERATOR_UI_DOWNLOAD"].flatMap(Double.init) {
            emit("progress", .speech, ["message": "Downloading the speech model. This happens once.", "percent": .number(percent),
                                       "bytes": .number(percent * 40_370_000), "totalBytes": 4_037_162_590])
        }
        switch environment["OPERATOR_UI_CLEANUP"] {
        case "downloading":
            emit("cleanupProgress", .speech, ["model": "qwen35-4b", "message": "Downloading Qwen3.5 4B. This happens once.", "percent": 67])
        case "error":
            emit("cleanupError", .speech, ["model": "qwen35-4b",
                                           "message": "Qwen3.5 4B could not be downloaded: the disk is full. Free up 3.4 GB and retry."])
        default: break
        }
        if environment["OPERATOR_UI_PRACTISED"] == "1" {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            model.history.save(DictationRunRecord(dictation: "practice", text: "This is my first dictation with Operator.",
                                                  created: formatter.string(from: Date().addingTimeInterval(1)),
                                                  seconds: 0.3, duration: 3.1, appId: "com.apple.Notes", appName: "Notes"))
        }
    }
}
#endif
