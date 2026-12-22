import Foundation
import Testing
@testable import OperatorCore

@MainActor
struct DictationReviewTests {
    @Test func actualCoordinatorKeepsRawCallsSeparateFromDeliveryAndSurvivesSpeechRestart() {
        let h = Harness()
        let id = h.pauseRecording()
        #expect(h.commands("record").last?["retainRecording"]?.bool == true)
        let raw: HelperJSON = ["id": "raw-one", "stage": "recognition", "output": "quen uses three terabytes"]
        h.emit("reviewStage", ["requestId": .string(id), "evidence": raw], .speech)
        h.emit("reviewStage", ["requestId": "wrong-session", "evidence": raw], .speech)
        h.emit("exited", ["restarting": true], .speech)
        h.loaded()
        h.emit("reviewStage", ["requestId": .string(id), "evidence": ["id": "raw-two", "stage": "recognition", "output": "Qwen uses three terabytes"]], .speech)
        h.control("stop"); h.audio(["requestId": .string(id)])
        h.result(id, "Qwen uses three terabytes.", ["recognition": "quen uses three terabytes", "recognitionSource": "fixture raw assembly", "seconds": 0.48, "workerStopSeconds": 0.62])
        #expect(h.runs.runs.first?.text == "Qwen uses 3 TB.")
        #expect(h.runs.runs.first?.review?["workerRequestSeconds"]?.double == 0.48)
        #expect(h.runs.runs.first?.review?["workerStopSeconds"]?.double == 0.62)
        #expect(h.runs.runs.first?.review?["workerFinal"]?.string == "Qwen uses three terabytes.")
        #expect(h.runs.runs.first?.review?["recognition"]?.string == "quen uses three terabytes")
        #expect(h.runs.evidence.filter { $0.fields["stage"]?.string == "recognition" }.count == 2)
        #expect(h.runs.evidence.first?.fields == raw)
        #expect(h.runs.evidence.last?.fields["stage"]?.string == "unitSymbols")
        #expect(h.commands("releaseAudio").last?["requestId"]?.string == id)
        h.emit("audioArchive", ["requestId": .string(id), "status": "failed", "message": "Disk full"])
        #expect(h.runs.audioSaveError?.contains("Disk full") == true)
    }
    @Test func concurrentCallerSessionsKeepTheirOwnStageEvidenceAndFinals() {
        let h = Harness(); h.loaded()
        _ = h.c.startSession("caller-one")
        let first = h.recordID
        h.emit("recording", ["requestId": .string(first)])
        _ = h.c.startSession("caller-two")
        let second = h.recordID
        h.audio(["requestId": .string(first)])
        h.emit("recording", ["requestId": .string(second)])
        for id in [first, second] {
            h.emit("reviewStage", ["requestId": .string(id), "evidence": ["stage": "recognition", "output": .string(id)]], .speech)
        }
        h.result(first, "First result", ["recognition": "First raw"])
        h.c.stopSession("caller-two") { _ in }
        h.audio(["requestId": .string(second)])
        h.result(second, "Second result", ["recognition": "Second raw"])
        #expect(h.runs.runs.count == 2)
        #expect(h.runs.runs.first?.review?["callerSession"]?.string == "caller-two")
        #expect(h.runs.runs.last?.review?["recognition"]?.string == "First raw")
        #expect(h.runs.evidence.filter { $0.fields["stage"]?.string == "recognition" }.map(\.id) == [first, second])
        #expect(h.commands("paste").isEmpty)
    }
    @Test func nativeFailureRetainsPendingReviewAndShortCancellationDiscardsIt() {
        let h = Harness(); let id = h.pauseRecording()
        #expect(h.runs.reviewStarts.last?.id == id)
        h.emit("exited", ["restarting": true], .native)
        #expect(h.runs.interruptions == [id])
        let cancelled = Harness(); let cancelledID = cancelled.pauseRecording()
        cancelled.gesture(.escape)
        #expect(cancelled.runs.discarded.contains(cancelledID))
    }
    @Test func cancelledLongDictationKeepsReviewAndCommandsAreExcluded() {
        let h = Harness(); let id = h.pauseRecording()
        h.clock.advance(21)
        h.gesture(.escape)
        h.audio(["requestId": .string(id)])
        h.result(id, "Kept cancellation", ["recognition": "kept cancellation"])
        #expect(h.runs.runs.first?.review?["cancelledToHistory"]?.bool == true)
        #expect(h.commands("paste").isEmpty)
        let command = Harness(router: true)
        command.loaded(); command.gesture(.command)
        let commandID = command.recordID
        #expect(command.commands("record").last?["retainRecording"]?.bool == false)
        command.emit("reviewStage", ["requestId": .string(commandID), "evidence": ["output": "command"]], .speech)
        #expect(command.runs.evidence.isEmpty)
    }
}
