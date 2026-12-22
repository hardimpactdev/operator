import Foundation
import Testing
@testable import OperatorCore

@Suite("private cleanup diagnostics")
struct CleanupDiagnosticsTests {
    private var diagnostic: HelperJSON {
        ["request": "r1", "part": 0, "model": "qwen35-4b", "operation": "rewrite", "category": "guard", "reason": "person",
         "source": "I use Milu and Hauser.", "modelInput": "I use Mealou and Hauzer.", "attemptedResponse": "You use Mealou and Hauzer.",
         "kept": "I use Mealou and Hauzer.", "seconds": 0.851, "corrections": [["heard": "Milu", "chosen": "Mealou"], ["heard": "Hauser", "chosen": "Hauzer"]],
         "debugDescription": "SECRET_INTERNAL_PAYLOAD"]
    }

    @Test func workerProjectionAndPrivateReload() throws {
        let event = try HelperEvent(line: HelperJSON.object([
            "type": "result", "requestId": "r1", "text": "I use Mealou and Hauzer.",
            "cleanup": ["model": "qwen35-4b", "status": "kept", "original": "I use Milu and Hauser.", "diagnostics": .array([diagnostic])]
        ]).encodedLine(), engine: .speech)
        let projected = try #require(DictationRules.runCleanup(event.cleanup))
        #expect(projected["status"]?.string == "kept")
        #expect(projected["original"]?.string == "I use Milu and Hauser.")
        let details = try #require(projected["diagnostics"]?.array?.first)
        #expect(details["attemptedResponse"]?.string == "You use Mealou and Hauzer.")
        #expect(details["modelInput"]?.string == "I use Mealou and Hauzer.")
        #expect(details["debugDescription"] == nil)
        var record = DictationRunRecord(dictation: "r1", text: "I use Mealou and Hauzer.", created: "2026-10-24T09:07:05Z")
        record.cleanup = projected
        let run = Run(record)
        let temp = StorageTempFolder()
        let store = StateStore(folder: temp.url.appending(path: "state"))
        try store.save(runs: [run])
        #expect(store.runs().first?.cleanup == run.cleanup)
        #expect(try storagePermissions(store.url(.runs)) == 0o600)
        #expect(try storagePermissions(store.folder) == 0o700)
        #expect(AppTexts.runDetails(run).contains("Dictionary fixes retained in that attempt: Milu → Mealou, Hauser → Hauzer"))
        #expect(AppTexts.runDetails(run).contains("state/runs.json"))
        let uploaded = try TranscriptUpload(record).json.encodedLine()
        #expect(!uploaded.contains("attemptedResponse") && !uploaded.contains("You use"))
        #expect(!uploaded.contains("SECRET_INTERNAL_PAYLOAD"))
        // Diagnostics have exactly the run's lifetime: eviction, individual deletion, clear.
        let newer = (0..<100).map { Run(id: "new-\($0)", text: "new") }
        try store.save(runs: newer + [run])
        #expect(store.runs().count == 100)
        #expect(!(String(decoding: try #require(try store.data(.runs)), as: UTF8.self)).contains("attemptedResponse"))
        try store.save(runs: [run] + newer)
        try store.save(runs: store.runs().filter { $0.id != "r1" })
        #expect(!store.runs().contains { $0.cleanup != nil })
        try store.save(runs: [run])
        try store.save(runs: [])
        #expect(store.runs().isEmpty)
        #expect(!(String(decoding: try #require(try store.data(.runs)), as: UTF8.self)).contains("You use"))
    }

    @Test func failuresStayFailuresAndLimitsSurviveUntrustedWorker() throws {
        var huge = diagnostic.object!
        huge["attemptedResponse"] = .string(String(repeating: "x", count: 20_000))
        let cleanup: HelperJSON = ["model": "qwen35-4b", "status": "skipped", "original": "Milu", "diagnostics": .array(Array(repeating: .object(huge), count: 20)),
                                   "layout": ["diagnostics": .array([diagnostic])]]
        let projected = try #require(DictationRules.runCleanup(cleanup))
        #expect(projected["status"]?.string == "skipped")
        #expect(projected["original"]?.string == "Milu")
        #expect(projected["diagnostics"]?.array?.count == 16)
        #expect(projected["diagnosticsOmitted"]?.int == 4)
        #expect(projected["diagnostics"]?.array?.first?["attemptedResponse"]?.string?.count == 4096)
        #expect(projected["diagnostics"]?.array?.first?["truncated"]?.bool == true)
        #expect(projected["layout"]?["diagnostics"]?.array?.first?["reason"]?.string == "person")
    }
}
