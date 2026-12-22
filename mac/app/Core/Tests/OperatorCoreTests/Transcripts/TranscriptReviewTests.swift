import Foundation
import Testing
@testable import OperatorCore

struct TranscriptReviewTests {
    @Test @MainActor func deletingOlderRecordInvalidatesArchivePageWithoutChangingRecentCache() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: [Run(id: "recent", text: "Recent")])
        let archive = try #require(history.archive)
        try archive.save(Run(id: "older", text: "Older archived text"))
        let recent = history.runs
        let revision = history.archiveDeletionRevision
        try await history.delete("older")
        #expect(history.runs == recent)
        #expect(history.archiveDeletionRevision == revision + 1)
        #expect(try archive.run(id: "older") == nil)
    }
    @Test func timingScopesStaySeparateAndNeverSumOverlappingWork() {
        var run = Run(id: "live", text: "text", seconds: 0.48, duration: 12)
        run.extra = ["workerStopSeconds": .double(0.62), "workerRequestSeconds": .double(0.48)]
        run.cleanup = .object(["seconds": .double(3.5), "stopSeconds": .double(0.18),
                              "layout": .object(["seconds": .double(1.8), "stopSeconds": .double(0.08)])])
        let summary = TranscriptReviewTimings.summary(run)
        #expect(summary.map(\.seconds) == [12, 0.62, 0.48])
        #expect(summary.map(\.value) == ["12.00 s", "0.62 s", "0.48 s"])
        #expect(TranscriptReviewTimings.stages(run).map(\.seconds) == [3.5, 0.18, 1.8, 0.08])
        #expect(summary[1].note.contains("Excludes capture transfer and paste"))
    }
    @Test func missingInvalidAndLegacyTimingsAreHonest() {
        var run = Run(id: "old", text: "text", seconds: 1.2)
        #expect(TranscriptReviewTimings.summary(run).map(\.value) == ["Not recorded", "Not recorded", "1.20 s"])
        #expect(TranscriptReviewTimings.stages(run).allSatisfy { $0.seconds == nil })
        run.extra["workerRequestSeconds"] = .null // New helper omitted it; older compatibility zero is not evidence.
        run.seconds = 0
        #expect(TranscriptReviewTimings.summary(run).last?.seconds == nil)
        for value in [Double.nan, .infinity, -1] { #expect(TranscriptReviewTimings.valid(value) == nil) }
        #expect(TranscriptReviewTimings.valid(0) == 0)
    }
    @Test func typingAndPlaybackAreNotApprovalAndOriginalApprovalKeepsDraft() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try TranscriptArchive(stateFolder: folder)
        var run = Run(id: "review", text: "Use 3 TB.")
        run.extra["recognition"] = .string("use three terabytes")
        try archive.save(run)
        var draft = TranscriptReviewDraft(original: "use three terabytes")
        #expect(draft.status == "Not reviewed")
        _ = try archive.detail(run.id) // Opening/listening does not create labels.
        #expect(try archive.detail(run.id)?.corrections.isEmpty == true)
        draft.text = "Use 3 TB, Nick."
        #expect(draft.status == "Unsaved changes")
        try archive.correct(run.id, stage: .recognition, target: try #require(draft.original), approvedUnchanged: true)
        let saved = try #require(try archive.detail(run.id)?.corrections.last)
        draft.didSave(saved)
        #expect(draft.text == "Use 3 TB, Nick.")
        #expect(draft.status == "Unsaved changes")
        let reopened = try TranscriptArchive(stateFolder: folder)
        let restored = TranscriptReviewDraft(original: draft.original, saved: try reopened.detail(run.id)?.corrections.last)
        #expect(restored.status == "Approved unchanged")
        #expect(restored.text == "use three terabytes")
        #expect(try reopened.detail(run.id)?.run.text == "Use 3 TB.")
    }
    @Test func savedCorrectionMatchesOnlyExactTextAndFrozenInput() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try TranscriptArchive(stateFolder: folder)
        var run = Run(id: "review", text: "Use 3 TB.")
        run.extra["recognition"] = .string("use three terabytes")
        try archive.save(run)
        try archive.correct(run.id, stage: .formatting, target: "Use 3 TB.\nThanks!", approvedUnchanged: false,
                            input: "Use 3 TB, Nick.", inputSource: "recognition-correction:1")
        let saved = try #require(try archive.detail(run.id)?.corrections.last)
        var draft = TranscriptReviewDraft(original: run.text, saved: saved, input: "use three terabytes", inputSource: "recognition-assembly")
        #expect(draft.status == "Correction approved")
        #expect(draft.input == "Use 3 TB, Nick.")
        try archive.correct(run.id, stage: .recognition, target: "Use 100%.", approvedUnchanged: false)
        #expect(draft.input == "Use 3 TB, Nick.")
        draft.input = "Use 100%."
        #expect(draft.status == "Unsaved changes")
        draft.input = saved.input
        draft.inputSource = "recognition-correction:2"
        #expect(draft.status == "Unsaved changes")
        draft.inputSource = saved.inputSource
        draft.text += " A new draft."
        draft.didSave(saved)
        #expect(draft.status == "Unsaved changes")
        let reopened = try TranscriptArchive(stateFolder: folder)
        #expect(try reopened.detail(run.id)?.corrections.first?.input == "Use 3 TB, Nick.")
        try archive.correct(run.id, stage: .formatting, target: run.text, approvedUnchanged: true, input: "old input")
        let old = try #require(try archive.detail(run.id)?.corrections.last)
        let migrated = TranscriptReviewDraft(original: run.text, saved: old, input: "new input", inputSource: "new source")
        #expect(migrated.input == "old input" && migrated.inputSource == nil)
        #expect(migrated.status == "Approved unchanged")
    }
    @Test func formattingFollowsFixedRecognitionUntilSavedOrChosen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try TranscriptArchive(stateFolder: folder)
        var run = Run(id: "follow", text: "Send it to Con.")
        run.extra["recognition"] = .string("send it to con")
        try archive.save(run)
        let start = TranscriptReviewDraft.formattingInput(original: "send it to con", recognition: nil)
        #expect(start.input == "send it to con" && start.source == "recognition-assembly")
        var draft = TranscriptReviewDraft(original: run.text, input: start.input, inputSource: start.source)
        draft.text = "Send it to Conn."
        try archive.correct(run.id, stage: .recognition, target: "send it to Conn", approvedUnchanged: false)
        let fixed = try #require(try archive.detail(run.id)?.corrections.last)
        let next = TranscriptReviewDraft.formattingInput(original: "send it to con", recognition: fixed)
        #expect(next.input == "send it to Conn" && next.source == "recognition-correction:\(fixed.id)")
        draft.follow(input: next.input, inputSource: next.source)
        #expect(draft.input == "send it to Conn")
        #expect(draft.text == "Send it to Conn.")
        #expect(draft.status == "Unsaved changes")
        // An input chosen by hand stays.
        var chosen = TranscriptReviewDraft(original: run.text, input: start.input, inputSource: start.source)
        chosen.input = "hand input"
        chosen.follow(input: next.input, inputSource: next.source)
        #expect(chosen.input == "hand input")
        // A saved formatting review keeps its own input.
        try archive.correct(run.id, stage: .formatting, target: "Send it to Conn.", approvedUnchanged: false,
                            input: "send it to con", inputSource: "recognition-assembly")
        var saved = TranscriptReviewDraft(original: run.text, saved: try archive.detail(run.id)?.corrections.last)
        saved.follow(input: next.input, inputSource: next.source)
        #expect(saved.input == "send it to con")
        #expect(saved.status == "Correction approved")
    }
}
