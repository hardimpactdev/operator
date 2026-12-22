import Foundation
import Testing
@testable import OperatorCore

/// Caller sessions (`/dictate/start {"session"}`): never pasted, answered by ID, finishing in the
/// background while the next recording starts.
@MainActor
@Suite("Caller sessions")
struct DictationSessionTests {
    let h = Harness()
    var replies: [String: DictationControlResult] { box.replies }
    private let box = Replies()

    @MainActor final class Replies { var replies: [String: DictationControlResult] = [:] }

    init() { h.loaded() }

    func start(_ session: String) -> DictationControlResult { h.c.startSession(session) }
    func stop(_ session: String, as key: String? = nil) {
        let box = box
        h.c.stopSession(session) { box.replies[key ?? session] = $0 }
    }
    func wait(_ session: String, as key: String) {
        let box = box
        h.c.waitSession(session) { box.replies[key] = $0 }
    }
    /// Starts `session` and lets operator-native report its recording; returns its request ID.
    func record(_ session: String) -> String {
        #expect(start(session).code == 202)
        let id = h.recordID
        h.emit("recording", ["requestId": .string(id)])
        return id
    }
    func audio(_ id: String) { h.audio(["requestId": .string(id)]) }

    @Test("a session starts while another transcribes, and neither pastes")
    func startWhileTranscribing() {
        let a = record("a")
        #expect(h.c.status == .recording)
        let b = start("b")
        #expect(b == DictationControlResult(code: 202, action: "start", status: "arming", session: "b"))
        #expect(h.commands("stop").count == 1)
        #expect(h.commands("record").count == 2)
        audio(a)
        #expect(h.transcribeID == a)
        #expect(h.c.status == .arming)
        h.result(a, "Hello from a")
        #expect(h.c.status == .arming)
        #expect(h.commands("paste").isEmpty && h.commands("copy").isEmpty && h.keys.pastes == 0)
        #expect(h.runs.runs.first?.text == "Hello from a")
        #expect(h.runs.runs.first?.delivery == .copied)
        #expect(h.releases() == [a])
        stop("a")
        #expect(replies["a"] == DictationControlResult(code: 200, status: "complete", session: "a", text: "Hello from a"))
    }

    @Test("tail preparation: each session's recording is prepared under its own request, and only while it records")
    func tailPreparationPerSession() {
        h.c.settings.pauseTranscription = true
        let a = record("a")
        #expect(h.commands("prepareTail").map { $0["requestId"]?.string } == [a])
        stop("a"); h.audio(["requestId": .string(a)])
        // The next session records while the first transcribes: its own request, nothing more for the first.
        let b = record("b")
        #expect(h.commands("prepareTail").map { $0["requestId"]?.string } == [a, b])
        h.emit("screenContextReady", ["requestId": .string(a), "context": "Late"])
        h.emit("screenContextReady", ["requestId": .string(b), "context": "Second"])
        #expect(h.commands("prepareTail").map { $0["requestId"]?.string } == [a, b, b])
        #expect(h.commands("prepareTail")[2]["context"]?.string == "Second")
        #expect(h.commands("transcribe").map { $0["requestId"]?.string } == [a])
        h.result(a, "Hello from a")
        stop("b"); h.audio(["requestId": .string(b), "context": "Second"])
        var prepared = h.commands("prepareTail")[2].object ?? [:], sent = h.commands("transcribe")[1].object ?? [:]
        for key in ["action", "samples", "speechEnd", "contextSource", "previousLanguage"] { prepared[key] = nil; sent[key] = nil }
        #expect(prepared == sent)
    }

    @Test("stop by ID waits for that session's transcript, not another's")
    func stopByID() {
        let a = record("a")
        stop("a")
        #expect(replies["a"] == nil)
        #expect(h.c.status == .ready)
        let b = record("b")
        audio(a)
        h.result("other", "not a")
        #expect(replies["a"] == nil)
        h.result(a, "only a")
        #expect(replies["a"]?.text == "only a")
        #expect(h.c.status == .recording)
        stop("b")
        audio(b)
        h.result(b, "b")
        #expect(replies["b"]?.text == "b")
    }

    @Test("overlapping sessions resolve independently and out of order")
    func overlapping() {
        let a = record("a")
        let b = record("b")
        stop("b"); stop("a")
        audio(a); audio(b)
        #expect(h.commands("transcribe").compactMap { $0["requestId"]?.string } == [a, b])
        h.result(b, "second")
        #expect(replies["b"]?.text == "second")
        #expect(replies["a"] == nil)
        h.result(a, "first")
        #expect(replies["a"]?.text == "first")
        #expect(h.c.status == .ready)
        // Finished sessions answer at once, for a few minutes.
        stop("a", as: "again")
        #expect(replies["again"]?.text == "first")
        h.clock.advance(DictationRules.sessionKeepSeconds + 1)
        stop("a", as: "expired")
        #expect(replies["expired"]?.code == 404)
    }

    @Test("an empty transcript completes with empty text")
    func emptyText() {
        let a = record("a")
        stop("a"); audio(a); h.result(a, "")
        #expect(replies["a"] == DictationControlResult(code: 200, status: "complete", session: "a", text: ""))
        #expect(h.runs.runs.first?.text == "" && h.runs.runs.first?.review != nil)
    }

    @Test("a session's audio waits for the model, without blocking the next recording")
    func waitsForModel() {
        h.emit("exited", [:], .speech)
        h.emit("restarted", [:], .speech)
        let a = record("a")
        stop("a"); audio(a)
        #expect(h.commands("transcribe").isEmpty)
        #expect(h.c.status.isArmable)
        h.loaded()
        #expect(h.transcribeID == a)
        h.result(a, "late")
        #expect(replies["a"]?.text == "late")
    }

    @Test("a session that arms when the next starts ends; one that never started completes empty")
    func armingOverlap() {
        #expect(start("a").code == 202)
        let a = h.recordID
        #expect(start("b").code == 202)
        let b = h.recordID
        #expect(a != b)
        #expect(h.commands("stop").count == 1)
        stop("a")
        h.emit("recording", ["requestId": .string(b)])
        #expect(replies["a"] == DictationControlResult(code: 200, status: "complete", session: "a", text: ""))
        #expect(h.c.status == .recording)
    }

    @Test("an arming session reports its recording later and still finishes")
    func armingThenRecording() {
        #expect(start("a").code == 202)
        let a = h.recordID
        #expect(start("b").code == 202)
        h.emit("recording", ["requestId": .string(a)])
        audio(a)
        h.emit("recording", ["requestId": .string(h.recordID)])
        h.result(a, "a text")
        stop("a")
        #expect(replies["a"]?.text == "a text")
        #expect(h.c.status == .recording)
    }

    @Test("a stop while the session arms finishes once recording starts")
    func stopWhileArming() {
        #expect(start("a").code == 202)
        let a = h.recordID
        stop("a")
        #expect(h.commands("stop").isEmpty)
        h.emit("recording", ["requestId": .string(a)])
        #expect(h.commands("stop").count == 1)
        #expect(h.c.status == .ready)
        audio(a); h.result(a, "armed")
        #expect(replies["a"]?.text == "armed")
    }

    @Test("dictation without a session is unchanged: busy while transcribing, then paste")
    func noSessionUnchanged() {
        h.control("start", paste: true); h.emit("recording"); h.control("stop"); h.audio()
        #expect(h.c.status == .transcribing)
        #expect(h.control("start")?.code == 409)
        #expect(start("a").code == 409)
        let id = h.transcribeID
        h.result(id, "Pasted text")
        #expect(h.commands("paste").count == 1)
        h.emit("pasted", ["requestId": .string(id)])
        #expect(h.c.status == .ready)
        #expect(record("a").isEmpty == false)
    }

    @Test("a shortcut recording is not ended by a session start; /dictate-stop ignores finishing sessions")
    func shortcutRecordingWins() {
        h.gesture(.double); h.emit("recording")
        #expect(start("a").code == 409)
        #expect(h.c.status == .recording)
        h.gesture(.single)
        h.audio()
        h.result(h.transcribeID, "")
        let a = record("a")
        stop("a")
        h.control("stopAndWait", id: "completion")
        #expect(h.reply("completion") == 409)
        audio(a); h.result(a, "fine")
        #expect(replies["a"]?.text == "fine")
    }

    @Test("cancel by ID cancels only that session")
    func cancelByID() {
        let a = record("a")
        let b = record("b")
        stop("a")
        audio(a)
        #expect(h.c.cancelSession("a") == DictationControlResult(code: 202, action: "cancel", status: "recording", session: "a"))
        #expect(replies["a"] == DictationControlResult(code: 409, error: "Dictation cancelled", session: "a"))
        #expect(h.releases().contains(a))
        h.result(a, "ignored")
        #expect(h.runs.runs.isEmpty)
        #expect(h.c.status == .recording)
        #expect(h.c.cancelSession("a").code == 200)
        stop("b", as: "b-wait")
        #expect(h.c.cancelSession("c").code == 404)
        // Cancelling the recording session cancels capture.
        let c = record("c")
        #expect(h.c.cancelSession("c").code == 202)
        #expect(h.commands("cancel").last?["reason"]?.string == "api")
        #expect(h.c.status == .ready)
        _ = b; _ = c
    }

    @Test("Escape and Return belong to the caller during a session: no reservation, no cancel or stop")
    func keysBelongToTheCaller() {
        let a = record("a")
        #expect(h.status.statuses.last?.callerSession == true)
        #expect(KeyReservation(h.status.statuses.last!) == .none)
        h.gesture(.escape)
        h.gesture(.submit)
        #expect(h.c.status == .recording)
        #expect(h.commands("cancel").isEmpty && h.commands("stop").isEmpty)
        #expect(h.c.cancelSession("a").code == 202)
        #expect(h.commands("cancel").last?["reason"]?.string == "api")
        #expect(h.status.statuses.last?.callerSession == false)
        // Dictation without a session keeps both keys.
        h.control("start"); h.emit("recording")
        #expect(KeyReservation(h.status.statuses.last!) == KeyReservation(escape: true, submit: true))
        h.gesture(.escape)
        #expect(h.c.status == .ready)
        _ = a
    }

    @Test("a wait never stops the session, and answers once the shortcut or the next start ends it")
    func waitForTheEnd() {
        wait("missing", as: "missing")
        #expect(replies["missing"]?.code == 404)
        let a = record("a")
        wait("a", as: "a waits")
        #expect(h.c.status == .recording)
        #expect(h.commands("stop").isEmpty)
        // The dictation shortcut ends the caller's session; the caller did not stop it.
        h.gesture(.toggle)
        #expect(h.commands("stop").count == 1)
        audio(a); h.result(a, "From the shortcut")
        #expect(replies["a waits"] == DictationControlResult(code: 200, status: "complete", session: "a", text: "From the shortcut"))
        let b = record("b")
        wait("b", as: "b waits")
        let c = record("c")
        audio(b); h.result(b, "Ended by the next start")
        #expect(replies["b waits"]?.text == "Ended by the next start")
        // A wait times out like a stop, and the session keeps recording.
        wait("c", as: "c waits")
        h.clock.advance(DictationRules.completionTimeout)
        #expect(replies["c waits"]?.code == 504)
        #expect(h.c.status == .recording)
    }

    @Test("unknown and reused IDs")
    func unknownAndReused() {
        stop("missing")
        #expect(replies["missing"] == DictationControlResult(code: 404, error: "Unknown session", session: "missing"))
        _ = record("a")
        #expect(start("a") == DictationControlResult(code: 200, action: "unchanged", status: "recording", session: "a"))
        stop("a")
        #expect(start("a").code == 409)
    }

    @Test("a stop times out after 119 s; the transcript stays available")
    func timeout() {
        let a = record("a")
        stop("a")
        h.clock.advance(DictationRules.completionTimeout)
        #expect(replies["a"]?.code == 504)
        audio(a); h.result(a, "after")
        stop("a", as: "later")
        #expect(replies["later"]?.text == "after")
    }

    @Test("a worker error fails only that session")
    func failure() {
        let a = record("a")
        stop("a"); audio(a)
        let b = record("b")
        h.emit("error", ["requestId": .string(a), "message": "Decode failed"], .speech)
        #expect(replies["a"] == DictationControlResult(code: 500, error: "Decode failed", session: "a"))
        #expect(h.c.status == .recording)
        #expect(h.c.error.isEmpty)
        _ = b
    }

    @Test("the control handler routes sessions")
    func handler() async {
        let handler = CoordinatorControlHandler { h.c }
        let start = await handler.handleDictation(DictationRequest(id: "1", action: .start, paste: nil, session: "s", expires: .now + .seconds(3)))
        #expect(start == ControlReply(code: 202, ["action": "start", "status": "arming", "session": "s"]))
        let id = h.recordID
        h.emit("recording", ["requestId": .string(id)])
        let waiting = Task { await handler.handleDictation(DictationRequest(id: "2", action: .stop, paste: nil, session: "s", expires: .now + .seconds(120))) }
        await h.settle()
        audio(id); h.result(id, "Handled")
        #expect(await waiting.value == ControlReply(code: 200, ["status": "complete", "session": "s", "text": "Handled"]))
        let unknown = await handler.handleDictation(DictationRequest(id: "3", action: .cancel, paste: nil, session: "x", expires: .now + .seconds(3)))
        #expect(unknown.code == 404)
    }
}
