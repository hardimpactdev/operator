import Foundation
import SQLite3
import Testing
@testable import OperatorCore

struct TranscriptArchiveTests {
    func temporary() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("operator-review-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    func run(_ id: String) -> Run {
        var run = Run(id: id, text: "Use 3 TB.", mode: .dictation, created: "2026-11-04T10:00:00Z")
        run.extra = ["reviewVersion": .int(1), "recognition": .string("use three terabytes"), "workerFinal": .string("Use three terabytes.")]
        return run
    }
    @Test func evidenceBatchPreservesOrderAndCannotRestoreDeletedRuns() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        try archive.save(run("kept"))
        try archive.delete("deleted")
        let first = TranscriptArchive.Entry(id: "first", fields: .object([:]))
        let second = TranscriptArchive.Entry(id: "second", fields: .object([:]))
        try archive.append([(first, "deleted"), (first, "kept"), (second, "kept"), (first, "kept")])
        let reopened = try TranscriptArchive(stateFolder: dir)
        #expect(try reopened.detail("kept")?.stages.map(\.id) == ["first", "second"])
        #expect(try reopened.detail("deleted") == nil)
    }
    @Test func archiveSurvivesCapRestartAndMigrationWithoutInventingEvidence() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let legacy = Run(id: "legacy", text: "Only final text", model: "cohere-transcribe")
        let archive = try TranscriptArchive(stateFolder: dir)
        try archive.migrate([legacy])
        for index in 0..<125 { try archive.save(run("\(index)")) }
        let reopened = try TranscriptArchive(stateFolder: dir)
        let first = try reopened.page(limit: 100)
        #expect(first.runs.count == 100)
        #expect(first.runs.first?.id == "124")
        let second = try reopened.page(before: first.next, limit: 100)
        #expect(second.runs.count == 26)
        let detail = try #require(try reopened.detail("legacy"))
        #expect(detail.run.extra["recognition"] == nil)
        #expect(detail.stages.isEmpty && detail.corrections.isEmpty)
        #expect(detail.audio == .unavailable)
        try reopened.delete("legacy")
        try reopened.migrate([legacy])
        #expect(try reopened.run(id: "legacy") == nil)
    }
    @Test func correctionsAreIndependentVersionedAndRequireExplicitApproval() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        try archive.save(run("one"))
        #expect(try archive.detail("one")?.corrections.isEmpty == true)
        try archive.correct("one", stage: .recognition, target: "Use 3 TB, Nick.", approvedUnchanged: false)
        try archive.correct("one", stage: .formatting, target: "Use 3 TB.\nNick.", approvedUnchanged: false,
                            input: "Use 3 TB, Nick.", inputSource: "recognition correction")
        try archive.correct("one", stage: .recognition, target: "Use 100%.", approvedUnchanged: false)
        try archive.correct("one", stage: .formatting, target: "Use 3 TB.", approvedUnchanged: true,
                            input: "use three terabytes", inputSource: "recognition assembly")
        #expect(throws: ArchiveError.self) {
            try archive.correct("one", stage: .recognition, target: "different", approvedUnchanged: true)
        }
        #expect(throws: ArchiveError.self) {
            try archive.correct("one", stage: .formatting, target: "text", approvedUnchanged: false)
        }
        let reopened = try TranscriptArchive(stateFolder: dir)
        let detail = try #require(try reopened.detail("one"))
        #expect(detail.run.text == "Use 3 TB.")
        #expect(detail.corrections.count == 4)
        #expect(detail.corrections[1].input == "Use 3 TB, Nick.")
        #expect(detail.corrections.last?.approvedUnchanged == true)
        #expect(Set(detail.corrections.map(\.id)).count == 4)
        #expect(detail.corrections.allSatisfy { !$0.created.isEmpty })
        var changed = run("one"); changed.text = "Overwritten original"; try reopened.save(changed)
        #expect(try reopened.run(id: "one")?.text == "Use 3 TB.")
    }
    @Test func faultsAppendAndTheLastOneCounts() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        try archive.save(run("one"))
        #expect(try archive.detail("one")?.fault == nil)
        try archive.markFault("one", source: .formatting)
        try archive.markFault("one", source: .recognition)
        let reopened = try TranscriptArchive(stateFolder: dir)
        let detail = try #require(try reopened.detail("one"))
        #expect(detail.faults.map(\.source) == [.formatting, .recognition])
        #expect(detail.fault == .recognition)
        #expect(detail.faults.allSatisfy { !$0.created.isEmpty })
        #expect(throws: ArchiveError.self) { try reopened.markFault("missing", source: .both) }
        try reopened.delete("one")
        try reopened.save(run("one"))
        #expect(try reopened.detail("one") == nil)
        #expect(throws: ArchiveError.self) { try reopened.markFault("one", source: .neither) }
    }
    @Test func rowMarksReadTheLastMarkPerRun() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        for id in ["a", "b", "c"] { try archive.save(run(id)) }
        try archive.markFault("a", source: .recognition)
        try archive.markFault("a", source: .neither)
        try archive.markFault("b", source: .both)
        #expect(try archive.faults(["a", "b", "c"]) == ["a": .neither, "b": .both])
        #expect(try archive.faults([]).isEmpty)
    }
    @MainActor @Test func historyMarksCorrectAndKeepsMarksAcrossLaunches() async throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = StateStore(folder: dir)
        let history = TranscriptHistory(store: store, runs: [run("one"), run("two")])
        try await history.markFault("one", source: .neither)
        #expect(history.faults == ["one": .neither])
        let reopened = TranscriptHistory(store: store)
        #expect(reopened.faults["one"] == .neither && reopened.faults["two"] == nil)
        try await reopened.delete("one")
        #expect(reopened.faults["one"] == nil)
    }
    @Test func markingAStageWrongKeepsTheOtherStage() {
        typealias Source = TranscriptArchive.Fault.Source
        #expect(Source.marking(.recognition, wrong: nil) == .recognition)
        #expect(Source.marking(.recognition, wrong: .neither) == .recognition)
        #expect(Source.marking(.formatting, wrong: .recognition) == .both)
        #expect(Source.marking(.recognition, wrong: .formatting) == .both)
        #expect(Source.marking(.formatting, wrong: .both) == .both)
        #expect(Source.both.isWrong(.recognition) && Source.both.isWrong(.formatting))
        #expect(Source.recognition.isWrong(.recognition) && !Source.recognition.isWrong(.formatting))
        #expect(!Source.neither.isWrong(.recognition) && !Source.neither.isWrong(.formatting))
    }
    @Test func stagesRemainDistinctAndSessionScoped() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        let raw = TranscriptArchive.Entry(fields: .object(["stage": .string("recognition"), "output": .string("quen and three terabytes")]))
        try archive.append(raw, run: "a")
        try archive.append(.init(fields: .object(["stage": .string("qwenRewrite"), "input": .string("Qwen and three terabytes"), "output": .string("Qwen and three terabytes.")])), run: "a")
        try archive.append(.init(fields: .object(["stage": .string("recognition"), "output": .string("Other session")])), run: "b")
        try archive.save(run("b")); try archive.save(run("a"))
        #expect(try archive.detail("a")?.stages.count == 2)
        #expect(try archive.detail("a")?.stages.first == raw)
        #expect(try archive.detail("b")?.stages.count == 1)
        try archive.append(raw, run: "a")
        #expect(try archive.detail("a")?.stages.count == 2)
    }
    @Test func deletionRemovesAudioCorrectionsEvidenceAndRejectsLateWrites() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        let id = "../untrusted/session"
        try archive.save(run(id))
        let audioDir = archive.recordingFolder(id)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 100).write(to: audioDir.appendingPathComponent("audio.wav"))
        try archive.correct(id, stage: .recognition, target: "Correct", approvedUnchanged: false)
        try archive.append(.init(fields: .string("evidence")), run: id)
        try archive.delete(id)
        #expect(!FileManager.default.fileExists(atPath: audioDir.appendingPathComponent("audio.wav").path))
        #expect(FileManager.default.fileExists(atPath: audioDir.appendingPathComponent("deleted").path))
        try archive.save(run(id)); try archive.append(.init(fields: .string("late")), run: id)
        #expect(try archive.detail(id) == nil)
        #expect(try archive.page().runs.isEmpty)
    }
    @Test func completePartialRecoversOnlyWhenStoppedSampleCountMatches() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        var complete = run("complete"); complete.extra["sampleCount"] = .int(2)
        try archive.save(complete)
        let audioDir = archive.recordingFolder("complete")
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        var wav = Data("RIFF".utf8)
        func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        u32(36); wav.append(Data("WAVEfmt ".utf8)); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        wav.append(Data("data".utf8)); u32(0); u16(100); u16(200)
        try wav.write(to: audioDir.appendingPathComponent("audio.partial"))
        let reopened = try TranscriptArchive(stateFolder: dir)
        let detail = try #require(try reopened.detail("complete"))
        guard case .available(let url) = detail.audio else { Issue.record("Full partial recording did not recover"); return }
        #expect(try Data(contentsOf: url).suffix(4) == wav.suffix(4))
        var short = run("short"); short.extra["sampleCount"] = .int(4)
        try archive.save(short)
        let shortDir = archive.recordingFolder("short")
        try FileManager.default.createDirectory(at: shortDir, withIntermediateDirectories: true)
        try wav.write(to: shortDir.appendingPathComponent("audio.partial"))
        #expect(try reopened.detail("short")?.audio == .incomplete)
        try Data(repeating: 0, count: 52).write(to: shortDir.appendingPathComponent("audio.wav"))
        #expect(try reopened.detail("short")?.audio == .failed("Recording is empty or damaged"))
    }

    @Test func pendingRecoveryDoesNotInventFinalsOrOverwriteCompletedRecords() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        var pending = run("interrupted"); pending.text = ""; pending.extra.removeValue(forKey: "recognition")
        try archive.begin(pending)
        try archive.append(.init(fields: .object(["stage": .string("recognition"), "output": .string("partial actual output")])), run: pending.id)
        try archive.begin(run("finished")); try archive.save(run("finished"))
        try archive.begin(run("cancelled")); try archive.delete("cancelled")
        let reopened = try TranscriptArchive(stateFolder: dir)
        try reopened.recoverInterrupted()
        let detail = try #require(try reopened.detail(pending.id))
        #expect(detail.run.text.isEmpty)
        #expect(detail.run.extra["recognition"] == nil)
        #expect(detail.run.extra["interrupted"]?.string != nil)
        #expect(detail.stages.count == 1)
        #expect(try reopened.run(id: "finished")?.text == "Use 3 TB.")
        #expect(try reopened.run(id: "finished")?.extra["interrupted"] == nil)
        #expect(try reopened.run(id: "cancelled") == nil)
    }
    @Test func failedAudioEvidenceSurvivesWithoutErrorSidecarAndInvalidCountsDoNotTrap() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        var record = run("failure"); record.extra["sampleCount"] = .double(1e100)
        try archive.save(record)
        try archive.append(.init(fields: .object(["stage": .string("audioArchive"), "status": .string("failed"), "reason": .string("Permission denied")])), run: record.id)
        #expect(try archive.detail(record.id)?.audio == .failed("Permission denied"))
        #expect(archive.audio(record.id, samples: Int.max) == .failed("Invalid recording sample count"))
    }
    @Test func missingFailedIncompleteAndUnsafeAudioAreHonest() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        try archive.save(run("a"))
        #expect(try archive.detail("a")?.audio == .missing)
        let audioDir = archive.recordingFolder("a")
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try Data([1, 2]).write(to: audioDir.appendingPathComponent("audio.partial"))
        #expect(try archive.detail("a")?.audio == .incomplete)
        try Data("Disk full".utf8).write(to: audioDir.appendingPathComponent("error.txt"))
        #expect(try archive.detail("a")?.audio == .failed("Disk full"))
        try FileManager.default.removeItem(at: audioDir)
        try FileManager.default.createSymbolicLink(at: audioDir, withDestinationURL: dir)
        #expect(try archive.detail("a")?.audio == .failed("Recording path is not safe"))
        #expect(throws: ArchiveError.self) { try archive.delete("a") }
        let mode = try FileManager.default.attributesOfItem(atPath: archive.folder.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        let fileMode = try FileManager.default.attributesOfItem(atPath: archive.folder.appendingPathComponent("archive.sqlite").path)[.posixPermissions] as? Int
        #expect(fileMode == 0o600)
    }

    // MARK: Observed edits

    private func pasted(_ id: String, _ text: String, raw outputs: [String] = [], model: String = "cohere-transcribe",
                        in archive: TranscriptArchive) throws {
        try archive.save(Run(id: id, text: text, mode: .dictation, appId: "test.editor", appName: "Editor"))
        for output in outputs {
            try archive.append(.init(fields: .object(["stage": .string("recognition"), "status": .string("completed"),
                                                      "model": .string(model), "output": .string(output)])), run: id)
        }
    }

    @Test func databaseWithoutObservedEditsUpgradesInPlace() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let suggestion = DictionarySuggestion(term: "Hauzer", heard: "hauser", count: 2, apps: [], newPhraseIn: nil)
        var before: TranscriptArchive.Detail?
        do {
            let archive = try TranscriptArchive(stateFolder: dir)
            try pasted("one", "Use Qwen.", raw: ["use kwen"], in: archive)
            try archive.markFault("one", source: .both)
            try archive.correct("one", stage: .recognition, target: "Use Qwen", approvedUnchanged: false)
            try archive.dismiss(suggestion)
            before = try archive.detail("one")
        }
        var db: OpaquePointer?
        let path = dir.appendingPathComponent("transcription-archive/archive.sqlite").path
        try #require(sqlite3_open(path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "DROP TABLE observed_edits", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        for _ in 0..<2 {
            let upgraded = try TranscriptArchive(stateFolder: dir)
            let after = try #require(try upgraded.detail("one"))
            #expect(after.run == before?.run && after.stages == before?.stages)
            #expect(after.corrections == before?.corrections && after.faults == before?.faults)
            #expect(try upgraded.recordObservedEdit(runId: "one", pasted: "Qwen", edited: "Kwen", app: nil))
        }
        #expect(try TranscriptArchive(stateFolder: dir).observedEdits("one").count == 2)
        try #require(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT key FROM metadata WHERE key LIKE 'dismissed:%'", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        #expect(String(cString: sqlite3_column_text(stmt, 0)) == "dismissed:" + suggestion.id)
    }

    @Test func observedEditsStayApartFromReviewLabelsAndGoWithTheirRun() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        try pasted("one", "Ask Quen now", in: archive)
        try pasted("two", "Ask Quen now", in: archive)
        for id in ["one", "two"] { #expect(try archive.recordObservedEdit(runId: id, pasted: "Quen", edited: "Qwen", app: nil)) }
        let edit = try #require(try archive.observedEdits("one").first)
        #expect(edit.heard == "Quen" && edit.pasted == "Quen" && edit.edited == "Qwen")
        #expect(edit.app == AppRef(id: "test.editor", name: "Editor"))
        let detail = try #require(try archive.detail("one"))
        #expect(detail.corrections.isEmpty && detail.faults.isEmpty && detail.stages.isEmpty)
        #expect(detail.run.text == "Ask Quen now")

        #expect(try !archive.recordObservedEdit(runId: "missing", pasted: "Quen", edited: "Qwen", app: nil))
        #expect(try archive.observedEdits("missing").isEmpty)
        for (from, to) in [("Quen", "Quen"), ("Quen", "Quen!"), ("Quen", ""), ("", "Qwen"), ("Quen", "Quen now")] {
            #expect(try !archive.recordObservedEdit(runId: "one", pasted: from, edited: to, app: nil))
        }
        try archive.delete("one")
        #expect(try archive.observedEdits("one").isEmpty)
        #expect(try !archive.recordObservedEdit(runId: "one", pasted: "Quen", edited: "Qwen", app: nil))
        #expect(try archive.observedEdits("one").isEmpty)
        #expect(try archive.observedEdits("two").count == 1)
    }

    @Test(arguments: [
        // Cleanup changed the span; both neighbours fix its place.
        ("Please ask Gwen about it.", ["um please ask kwen about it"], "Gwen", "Qwen", "kwen"),
        // The edges of a whole recording count as neighbours.
        ("Gwen", ["kwen"], "Gwen", "Qwen", "kwen"),
        ("Open DesignKit", ["open design kit"], "DesignKit", "Design-Kit", "design kit"),
        // Unchanged words the caller included stay, and longer context finds the right "the".
        ("the cat saw the Gwen dev server", ["the cat saw the kwen dev server"], "the Gwen dev", "the Qwen dev", "the kwen dev"),
        // Live windows overlap and agree.
        ("I like it. Then ask Gwen about it", ["i like it then", "then ask kwen about", "ask kwen about it"], "Gwen", "Qwen", "kwen"),
        // Windows that stop inside the word or its neighbour do not contradict it.
        ("Then ask Gwen about it", ["then ask kw", "then ask kwen ab", "wen about it", "ask kwen about it"], "Gwen", "Qwen", "kwen"),
        // A window that fits two places agrees with one that fits only this place.
        ("Ask Ben about the build. Ask Gwen about the ticket.", ["ask kwen about", "ask kwen about the ticket"], "Gwen", "Qwen", "kwen"),
        // The same neighbours around another word are another place.
        ("Ask Gwen about the ticket. Ask Bob about it later.", ["ask kwen about the ticket", "ask bob about it later"], "Gwen", "Qwen", "kwen"),
    ])
    func observedEditFindsTheRawCohereSpan(_ text: String, _ raw: [String], _ from: String, _ to: String, _ heard: String) throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        try pasted("one", text, raw: raw, in: archive)
        try archive.recordObservedEdit(runId: "one", pasted: from, edited: to, app: nil)
        #expect(try archive.observedEdits("one").map(\.heard) == [heard])
    }

    @Test(arguments: [
        ("Ask Gwen now", []),                                            // no raw stage
        ("Ask Gwen now", ["something else entirely"]),                   // no place for it
        ("Ask Gwen or Gwen now", ["ask kwen or quen now"]),              // pasted twice
        ("Ask Gwen now", ["ask kwen now", "ask quen now"]),              // outputs disagree
        // Nothing covers the second clause, or only a window that also fits the first.
        ("Ask Ben about the build. Ask Gwen about the ticket.", ["ask ken about", "ask ken about the build"]),
        ("Ask Ben about the build. Ask Gwen about the ticket.", ["ask ken about"]),
        ("Ask Ben about the build. Ask Gwen about the ticket.", ["ask ken about", "ask kwen about the ticket"]),
        // Neighbours that need more context, or are cut off, still show a disagreement.
        ("Ask Gwen about the ticket. Talk about it later.", ["ask kwen about", "ask quen about the ticket talk about it later"]),
        ("Ask Gwen about the ticket", ["ask quen", "ask kwen about the ticket"]),
        ("Ask Gwen about the ticket", ["quen about the ticket", "ask kwen about the ticket"]),
        ("Ask Gwen now", ["ask um kwen now"]),                           // a filler beside it
        ("Ask Gwen now", ["ask kwen. today now"]),                       // two sentences
        ("Ask Gwen now", ["ask one two three four now"]),                // too long to be the word
        ("Please check Gwen now", ["please verify kwen now"]),           // a neighbour changed too
        ("Then ask Gwen", ["then ask kwen", "then ask"]),                // a window's end is not the text's
    ])
    func uncertainRawSpanFallsBackToThePastedWords(_ text: String, _ raw: [String]) throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        try pasted("one", text, raw: raw, in: archive)
        try archive.recordObservedEdit(runId: "one", pasted: "Gwen", edited: "Qwen", app: nil)
        #expect(try archive.observedEdits("one").map(\.heard) == ["Gwen"])
    }

    @Test func otherSpeechModelsAreNotRawCohere() throws {
        let dir = try temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let archive = try TranscriptArchive(stateFolder: dir)
        try pasted("one", "Ask Gwen now", raw: ["ask kwen now"], model: "whisper-large", in: archive)
        try archive.recordObservedEdit(runId: "one", pasted: "Gwen", edited: "Qwen", app: nil)
        #expect(try archive.observedEdits("one").map(\.heard) == ["Gwen"])
    }
}
