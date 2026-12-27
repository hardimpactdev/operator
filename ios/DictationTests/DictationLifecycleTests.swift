import XCTest
import UIKit
@testable import DictationHarness

/// Exercises the production controller/model, Darwin observer, Dictation and DictationStream.
/// Only the microphone and host field are test doubles; they model boundaries unavailable on a simulator.
@MainActor
final class DictationLifecycleTests: XCTestCase {
    private var app: Dictation!
    private var microphone: SyntheticMicrophone!
    private var keyboards: [KeyboardViewController] = []
    private var visible: Set<ObjectIdentifier> = []
    private var fixture: URL {
        let port = ProcessInfo.processInfo.environment["OPERATOR_FIXTURE_PORT"] ?? "18765"
        return URL(string: "http://127.0.0.1:\(port)")!
    }
    /// This test's name for the fixture, which drops late events of an earlier test.
    private var run = ""
    /// The harness request being dictated. Its number is in the server address, so the fixture's
    /// events name their request even when a cancelled stream never connected.
    private var request = 0

    override func setUp() async throws {
        for key in Shared.defaults.dictionaryRepresentation().keys where key.hasPrefix("dictation.") || key.hasPrefix("keyboard.") || key.hasPrefix("session.") {
            Shared.defaults.removeObject(forKey: key)
        }
        // An earlier run's fixture is gone: a keyboard that checks it refuses the mic. The app
        // writes the current address when it dictates.
        Shared.defaults.removeObject(forKey: Shared.Key.serverAddresses)
        Shared.defaults.set(true, forKey: Shared.Key.streamPhrases)
        UserDefaults.standard.removeObject(forKey: DictationLog.recentKey)
        UserDefaults.standard.removeObject(forKey: DictationLog.lastKey)
        run = UUID().uuidString
        request = 0
        try await control("reset", ["run": run])
        try newRequest()
        microphone = SyntheticMicrophone()
        app = Dictation(notes: NotesStore(file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), recorder: microphone)
    }

    override func tearDown() async throws {
        try await control("release")
        let metadata = try await records()
        let data = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        print("FIXTURE_METADATA \(name): \(String(decoding: data, as: UTF8.self))")
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "stream-metadata"
        attachment.lifetime = .keepAlways
        add(attachment)
        for keyboard in keyboards { hide(keyboard) }
        keyboards = []
        app.endSession()
        // A pending handoff can keep the old driver's Darwin observer alive after Stop.
        weak var previousDriver = app
        app = nil
        try await until("previous dictation driver released") { previousDriver == nil }
        microphone = nil
        Shared.defaults.set(0, forKey: Shared.Key.requestedAt)
        Shared.commit()
    }

    private func keyboard() -> (KeyboardViewController, TestField) {
        let controller = KeyboardViewController(nibName: nil, bundle: nil)
        controller.loadViewIfNeeded()
        let field = TestField()
        controller.model.target = field
        show(controller)
        keyboards.append(controller)
        return (controller, field)
    }

    private func show(_ keyboard: KeyboardViewController) {
        guard visible.insert(ObjectIdentifier(keyboard)).inserted else { return }
        keyboard.beginAppearanceTransition(true, animated: false)
        keyboard.endAppearanceTransition()
        keyboard.model.fullAccess = true // the test host is not installed as a real extension
    }

    private func hide(_ keyboard: KeyboardViewController) {
        guard visible.remove(ObjectIdentifier(keyboard)) != nil else { return }
        keyboard.beginAppearanceTransition(false, animated: false)
        keyboard.endAppearanceTransition()
    }

    private func control(_ path: String, _ body: [String: Any] = [:]) async throws {
        var request = URLRequest(url: fixture.appendingPathComponent("fixture/\(path)"))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    private func records() async throws -> [[String: Any]] {
        let (data, _) = try await URLSession.shared.data(from: fixture.appendingPathComponent("fixture/records"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    private func until(_ label: String, timeout: TimeInterval = 8, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), label)
        if !condition() { throw NSError(domain: label, code: 1) }
    }

    /// Gives the next dictation its own server address, before its Start.
    private func newRequest() throws {
        request += 1
        let address = fixture.appendingPathComponent("run/\(run)/\(request)").absoluteString
        UserDefaults.standard.set(address, forKey: "server.address")
        try ServerCredential.shared.save("synthetic-fixture", for: address)
    }

    /// Waits until the fixture recorded `event` for a request (the current one by default), and
    /// returns the records at that moment. The fixture answers when the event is recorded.
    @discardableResult
    private func recorded(_ event: String, request: Int? = nil, timeout: TimeInterval = 8) async throws -> [[String: Any]] {
        let number = request ?? self.request
        var call = URLRequest(url: fixture.appendingPathComponent("fixture/await"))
        call.httpMethod = "POST"
        call.httpBody = try JSONSerialization.data(withJSONObject: ["request": number, "event": event, "timeout": timeout])
        let (data, response) = try await URLSession.shared.data(for: call)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            XCTFail("fixture never recorded \(event) for request \(number): \(String(decoding: data, as: UTF8.self))")
            throw NSError(domain: event, code: 1)
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    /// The records once the streams of `succeeded` closed. "closed" is a stream's last event, so
    /// their results can no longer be missing or gain a duplicate. Checks that exactly those
    /// streams succeeded. Cancelled streams are not waited for: they may never connect.
    private func settled(succeeded: [Int], cancelled: [Int] = []) async throws -> [[String: Any]] {
        for number in succeeded { try await recorded("closed", request: number) }
        let events = try await records()
        XCTAssertEqual(streamViolations(events, succeeded: succeeded, cancelled: cancelled), [], "\(events)")
        return events
    }

    /// What in `events` breaks "each of `succeeded`, one after the other, streamed once with 6400
    /// samples and one result, and nothing else did": a missing, stale or duplicate event, one out
    /// of order in its stream, stops out of order, a failed stream or an upload.
    private func streamViolations(_ events: [[String: Any]], succeeded: [Int], cancelled: [Int] = []) -> [String] {
        var violations: [String] = []
        for number in succeeded {
            let own = events.filter { $0["request"] as? Int == number }
            let names = own.compactMap { $0["event"] as? String }
            if names != ["upgrade", "connect", "start", "stop", "result", "closed"] {
                violations.append("request \(number) recorded \(names)")
            }
            let stop = own.first { $0["event"] as? String == "stop" }
            if stop?["samples"] as? Int != 6400 || stop?["expected"] as? Int != 6400 {
                violations.append("request \(number) did not stop with 6400 samples")
            }
            if Set(own.compactMap { $0["id"] as? Int }).count != 1 { violations.append("request \(number) has no single stream") }
        }
        for event in events {
            let number = event["request"] as? Int, name = event["event"] as? String ?? "?"
            if let number, succeeded.contains(number) { continue }
            if let number, cancelled.contains(number), ["upgrade", "connect", "start", "disconnect", "closed"].contains(name) { continue }
            violations.append("unexpected \(name) for request \(number.map(String.init) ?? "none")")
        }
        // A stop is recorded before its result is sent, so stops come in the order of the requests.
        // Results are recorded after the send, each by its own stream: only their number counts.
        func requests(_ name: String) -> [Int] {
            events.filter { $0["event"] as? String == name }.compactMap { $0["request"] as? Int }
        }
        if requests("stop") != succeeded { violations.append("stops came for \(requests("stop"))") }
        if requests("result").sorted() != succeeded.sorted() { violations.append("results came for \(requests("result"))") }
        return violations
    }

    /// The first dictation of a session, with its stream up at the server: a stop before that is
    /// given up after 3 s, and the app uploads instead. `streams: false` for a dictation cancelled
    /// at once or whose socket cannot open.
    private func first(_ controller: KeyboardViewController, host: String = Shared.appBundleID, streams: Bool = true) async throws {
        try newRequest()
        // The first tap's persisted request, then the real operator://dictate entry point.
        Shared.defaults.set(Date().timeIntervalSince1970, forKey: Shared.Key.requestedAt)
        Shared.commit()
        app.openedFromKeyboard(host: host)
        try await until("first capture started") { self.app.state == .recording }
        try await until("app published session heartbeat") {
            Shared.commit()
            return Shared.sessionAlive
        }
        controller.model.refresh()
        if streams { try await recorded("start") }
        microphone.feed() // last: a caller can hide the keyboard before the phrase of this audio
    }

    /// The next dictation of the session, with its stream up at the server (see `first`).
    private func next(_ controller: KeyboardViewController) async throws {
        try newRequest()
        // Without a live heartbeat the mic opens the app instead of posting Start.
        try await until("session heartbeat") { Shared.commit(); return Shared.sessionAlive }
        controller.model.refresh()
        controller.model.micTapped() // actual Signal.start and app observer, no fake app
        try await until("next capture started") { self.app.state == .recording }
        controller.model.refresh()
        try await recorded("start")
        microphone.feed()
    }

    private func stop(_ controller: KeyboardViewController) async throws {
        controller.model.stopDictation() // actual Signal.stop
        try await until("capture completed") { self.app.state == .idle || self.app.state == .error }
        controller.model.refresh()
    }

    func testMeterReloadsBetweenResultNotifications() async throws {
        let (controller, _) = keyboard()
        let defaults = Shared.defaults
        defaults.set(Date().timeIntervalSince1970, forKey: Shared.Key.heartbeat)
        defaults.set("recording", forKey: Shared.Key.state)
        defaults.set(0, forKey: Shared.Key.requestedAt) // No result watch.
        controller.model.refresh()
        XCTAssertEqual(controller.model.state, .recording)

        // Model a remote write that only becomes visible when the reader reloads.
        controller.model.refreshMeter {
            defaults.set(Float(0.125), forKey: Shared.Key.level)
            defaults.set(1, forKey: Shared.Key.elapsed)
            Shared.commit()
        }
        XCTAssertEqual(controller.model.level, 0.125)
        XCTAssertEqual(controller.model.elapsed, 1)

        try await Task.sleep(for: .milliseconds(50))
        defaults.set(Float(0.25), forKey: Shared.Key.level)
        defaults.set(2, forKey: Shared.Key.elapsed)
        Shared.commit()
        Signal.meter.post()
        try await until("meter-only notification updates the visible keyboard") {
            controller.model.level == 0.25 && controller.model.elapsed == 2
        }
    }

    func testRetainedAppearedControllerCannotConsumeAnotherKeyboardResult() async throws {
        let (old, oldField) = keyboard()
        old.model.host = "net.shinyfrog.bear-iOS"
        // Reproduce the phone: no disappearance callback for Bear, then Notes appears.
        let (current, field) = keyboard()
        current.model.host = "com.apple.mobilenotes"
        current.model.type("x")
        XCTAssertEqual(field.text, "x", "ordinary typing works in the current keyboard")
        let now = Date().timeIntervalSince1970
        Shared.defaults.set(now - 1, forKey: Shared.Key.requestedAt)
        let result = Shared.DictationResult(id: UUID().uuidString, text: "Synthetic result",
                                           spoken: "Synthetic result", language: "en", at: now)
        Shared.writeResult(result)
        Shared.commit()
        old.model.refresh() // old observer wins the race, as it did on the phone
        XCTAssertNil(Shared.defaults.string(forKey: "keyboard.insertedID"))
        XCTAssertGreaterThan(Shared.defaults.double(forKey: Shared.Key.requestedAt), 0)
        current.model.refresh()
        old.model.refresh()
        current.model.refresh()
        XCTAssertEqual(oldField.insertions, 0)
        XCTAssertEqual(field.text, "x Synthetic result")
        XCTAssertEqual(field.insertions, 2, "one letter plus exactly one result")
    }

    func testRetainedAppearedControllerCannotConsumeAnotherKeyboardPhraseOrError() async throws {
        let (old, oldField) = keyboard()
        let (current, field) = keyboard()
        let now = Date().timeIntervalSince1970
        Shared.defaults.set(now, forKey: Shared.Key.requestedAt)
        Shared.defaults.set("recording", forKey: Shared.Key.state)
        Shared.defaults.set(now, forKey: Shared.Key.heartbeat)
        Shared.defaults.set(UUID().uuidString, forKey: Shared.Key.partialEpoch)
        Shared.writePartials([Shared.Partial(seq: 1, text: "Synthetic phrase", language: "en")])
        Shared.commit()
        old.model.refresh()
        XCTAssertEqual(oldField.insertions, 0)
        XCTAssertEqual(Shared.defaults.integer(forKey: "keyboard.insertedPartialSeq"), 0)
        current.model.refresh()
        XCTAssertEqual(field.text, "Synthetic phrase")
        Shared.defaults.set("error", forKey: Shared.Key.state)
        Shared.defaults.set("Synthetic error", forKey: Shared.Key.error)
        Shared.commit()
        old.model.refresh()
        XCTAssertGreaterThan(Shared.defaults.double(forKey: Shared.Key.requestedAt), 0)
        XCTAssertNil(old.model.notice)
        current.model.refresh()
        XCTAssertEqual(current.model.notice, "Synthetic error")
        XCTAssertEqual(Shared.defaults.double(forKey: Shared.Key.requestedAt), 0)
    }

    func testLateOldDisappearanceDoesNotRevokeNewKeyboard() async throws {
        let (old, _) = keyboard()
        let (current, field) = keyboard()
        hide(old) // teardown may arrive after the successor appears
        XCTAssertTrue(current.acceptsDictationResults)
        try await first(current)
        try await stop(current)
        XCTAssertEqual(field.insertions, 1)
        hide(current)
        show(old)
        XCTAssertTrue(old.acceptsDictationResults, "a real later appearance may become active again")
        XCTAssertFalse(current.acceptsDictationResults)
    }

    func testOldErrorMustNotConsumeNewRequestBeforeStart() async throws {
        let (keyboard, field) = keyboard()
        try await first(keyboard, streams: false)
        keyboard.model.cancelDictation()
        try await until("cancel completed") { self.app.state == .idle }
        Shared.defaults.set("error", forKey: Shared.Key.state)
        Shared.defaults.set("Old synthetic error", forKey: Shared.Key.error)
        Shared.commit()
        keyboard.model.refresh()
        try newRequest()
        keyboard.model.micTapped()
        // Same main-actor turn: Start is queued; changed/poll can read the old error.
        keyboard.model.refresh()
        XCTAssertGreaterThan(Shared.defaults.double(forKey: Shared.Key.requestedAt), 0,
                             "previous error must not acknowledge the new request")
        try await until("new capture") { self.app.state == .recording }
        keyboard.model.refresh()
        microphone.feed()
        try await recorded("start")
        try await stop(keyboard)
        XCTAssertNotNil(Shared.readResult(), "server returned a transcript")
        XCTAssertEqual(field.insertions, 1, "new request must insert once")
        print("EVIDENCE stale-error: serverResult=\(Shared.readResult() != nil) fieldInsertions=\(field.insertions)")
    }

    func testUnknownHostStartsAndManualReturnInserts() async throws {
        XCTAssertNil(KnownAppSchemes.returnURL(forHostId: "com.example.unmapped-host"))
        let (keyboard, field) = keyboard()
        Shared.defaults.set(Date().timeIntervalSince1970, forKey: Shared.Key.requestedAt)
        Shared.commit()
        hide(keyboard)
        field.connected = false
        app.openedFromKeyboard(host: "com.example.unmapped-host")
        try await until("cold capture") { self.app.state == .recording }
        XCTAssertNotNil(app.returnPrompt, "unknown host must get manual-return guidance")
        try await until("heartbeat") { Shared.commit(); return Shared.sessionAlive }
        field.connected = true
        show(keyboard)
        microphone.feed()
        try await recorded("start")
        try await stop(keyboard)
        XCTAssertEqual(field.insertions, 1)
        XCTAssertEqual(field.dropped, 0)
        XCTAssertNil(app.returnPrompt, "return guidance must clear when recording ends")
        print("EVIDENCE unmapped-host: prompt set, manual return inserts once")
    }

    func testColdErrorBeforeURLMustNotConsumeRequest() async throws {
        let (keyboard, field) = keyboard()
        app.endSession()
        Shared.defaults.set("error", forKey: Shared.Key.state)
        Shared.defaults.set("Old cold-start error", forKey: Shared.Key.error)
        Shared.commit()
        keyboard.model.refresh()
        // Exercise real micTapped/startDictation. Disconnect only its URL opener: a test
        // host cannot launch Operator. Restore the controller before any result refresh.
        keyboard.model.controller = nil
        keyboard.model.micTapped()
        keyboard.model.controller = keyboard
        keyboard.model.refresh()
        XCTAssertGreaterThan(Shared.defaults.double(forKey: Shared.Key.requestedAt), 0)
        hide(keyboard)
        app.openedFromKeyboard(host: "net.shinyfrog.bear-iOS")
        try await until("cold capture") { self.app.state == .recording }
        try await until("heartbeat") { Shared.commit(); return Shared.sessionAlive }
        show(keyboard)
        microphone.feed()
        try await recorded("start")
        try await stop(keyboard)
        XCTAssertEqual(field.insertions, 1)
        print("EVIDENCE cold-error: result=\(Shared.readResult() != nil) insertions=\(field.insertions)")
    }

    func testPartialThenSuccessfulUploadMustNotLoseTail() async throws {
        try await control("config", ["partial": true, "error": true, "upload_success": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        try await until("partial inserted") { keyboard.model.refresh(); return field.text == "Alpha phrase." }
        microphone.feed() // distinct retained audio after the committed phrase
        try await stop(keyboard)
        XCTAssertEqual(Shared.readResult()?.spoken, "Alpha phrase. Beta tail.")
        let events = try await records()
        XCTAssertEqual(events.filter { $0["event"] as? String == "upload-success" }.count, 1)
        XCTAssertEqual(events.first { $0["event"] as? String == "stop" }?["samples"] as? Int, 12800)
        print("EVIDENCE fallback-tail: fullRecovered=\(Shared.readResult()?.spoken == "Alpha phrase. Beta tail.") fieldHasTail=\(field.text.contains("Beta")) insertions=\(field.insertions)")
        // The keyboard confirmed inserting the phrase, so the upload's text after it is typed.
        XCTAssertEqual(field.text, "Alpha phrase. Beta tail.", "successful recovery must not silently lose B")
        XCTAssertEqual(field.insertions, 2)
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")?["recovery"] as? String, "exact-prefix")
    }

    /// Upload recovery with Paragraphs and lists: the phrase the keyboard typed stays, and only
    /// what follows it is laid out (the server gets the typed text as read-only context), so no
    /// list item is typed twice.
    func testUploadRecoveryLaysOutOnlyTheRemainder() async throws {
        try await control("config", ["partial": true, "error": true, "upload_success": true, "upload_list": true])
        for key in [Shared.Key.layout, Shared.Key.layoutApps, Shared.Key.layoutNotes] { Shared.defaults.removeObject(forKey: key) }
        let (keyboard, field) = keyboard()
        try await first(keyboard, host: "com.apple.mobilemail")
        try await until("partial inserted") { keyboard.model.refresh(); return field.text == "Alpha phrase." }
        microphone.feed()
        try await stop(keyboard)
        XCTAssertEqual(field.text, "Alpha phrase. I want:\n- apples\n- pears\n- plums")
        XCTAssertEqual(field.insertions, 2)
        let events = try await records()
        XCTAssertNil(events.last { $0["event"] as? String == "upload-options" }?["layout"] as? String, "the upload is plain: the whole text is not laid out")
        let layout = events.last { $0["event"] as? String == "layout" }
        XCTAssertEqual(layout?["text"] as? String, "I want apples, pears and plums.")
        XCTAssertEqual(layout?["context"] as? String, "Alpha phrase.")
        let note = UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")
        XCTAssertEqual(note?["recovery"] as? String, "exact-prefix")
        XCTAssertEqual(note?["laidOut"] as? Bool, true)
    }

    /// The race: a phrase handed to the keyboard is typed only after the stream has failed. The
    /// recovery waits for its confirmation, so the keyboard types the phrase and the recovery the
    /// rest, each once.
    func testPhraseConfirmedAfterTheStopIsNotTypedAgain() async throws {
        try await control("config", ["partial": true, "error": true, "upload_success": true, "hold": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        hide(keyboard) // the phrase arrives while no field can take it
        try await until("partial received") { Shared.readPartials().count == 1 }
        microphone.feed()
        keyboard.model.stopDictation()
        try await until("transcribing") { self.app.state == .transcribing }
        try await control("release") // the stream fails now; the recovery waits for the keyboard
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(field.insertions, 0, "the hidden keyboard typed nothing")
        show(keyboard)
        keyboard.model.refresh() // types the phrase and confirms it during the wait
        XCTAssertEqual(field.text, "Alpha phrase.")
        try await until("capture completed") { self.app.state == .idle || self.app.state == .error }
        keyboard.model.refresh()
        XCTAssertEqual(field.text, "Alpha phrase. Beta tail.")
        XCTAssertEqual(field.insertions, 2, "the keyboard typed the phrase once, the recovery the rest")
        let note = UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")
        XCTAssertEqual(note?["recovery"] as? String, "exact-prefix")
        XCTAssertGreaterThan(note?["recoveryWaitMs"] as? Double ?? 0, 100)
    }

    /// After a typed phrase the server sends the tail before it transcribes the whole recording:
    /// the keyboard types it at once, and the final text later types nothing.
    func testTailIsTypedBeforeTheFinalText() async throws {
        try await control("config", ["partial": true, "hold_final": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        try await until("partial inserted") { keyboard.model.refresh(); return field.text == "Alpha phrase." }
        microphone.feed()
        keyboard.model.stopDictation()
        try await until("tail typed while the final text is held") { keyboard.model.refresh(); return field.text == "Alpha phrase. Beta tail." }
        XCTAssertEqual(field.insertions, 2)
        let held = try await records()
        XCTAssertFalse(held.contains { $0["event"] as? String == "result" }, "the tail came before the result")
        try await control("release_final")
        try await recorded("result")
        try await Task.sleep(for: .milliseconds(200))
        keyboard.model.refresh()
        XCTAssertEqual(field.text, "Alpha phrase. Beta tail.")
        XCTAssertEqual(field.insertions, 2, "the final text is never typed again")
        XCTAssertEqual(Shared.readResult()?.spoken, "Alpha phrase. Beta tail.")
        let note = UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")
        XCTAssertEqual(note?["tailFirst"] as? Bool, true)
        XCTAssertNotNil(note?["tailReceivedFromStopMs"] as? Double)
        XCTAssertLessThanOrEqual(try XCTUnwrap(note?["stopToPublicationMs"] as? Double), try XCTUnwrap(note?["stopToFinalMs"] as? Double))
    }

    /// The final text fails after the tail was typed: no upload, no error, nothing typed again.
    func testFailedFinalAfterTheTailTypesNothingAgain() async throws {
        try await control("config", ["partial": true, "final_error": true, "upload_success": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        try await until("partial inserted") { keyboard.model.refresh(); return field.text == "Alpha phrase." }
        microphone.feed()
        try await stop(keyboard)
        try await recorded("error")
        try await Task.sleep(for: .milliseconds(300))
        keyboard.model.refresh()
        XCTAssertEqual(field.text, "Alpha phrase. Beta tail.")
        XCTAssertEqual(field.insertions, 2)
        XCTAssertEqual(app.state, .idle)
        let events = try await records()
        XCTAssertFalse(events.contains { ($0["event"] as? String)?.hasPrefix("upload") == true }, "no upload after the tail was typed")
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")?["path"] as? String, "stream-tail")
    }

    /// A server without the early tail: the final result carries the tail, as before.
    func testOldServerWithoutTailMessageTypesTheFinalTail() async throws {
        try await control("config", ["partial": true, "old_server": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        try await until("partial inserted") { keyboard.model.refresh(); return field.text == "Alpha phrase." }
        microphone.feed()
        try await stop(keyboard)
        XCTAssertEqual(field.text, "Alpha phrase. Beta tail.")
        XCTAssertEqual(field.insertions, 2)
        XCTAssertNil(UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")?["tailFirst"])
    }

    /// A tail that starts a new paragraph keeps its line break when the keyboard types it.
    func testStreamTailKeepsItsLeadingParagraphBreak() async throws {
        try await control("config", ["partial": true, "tail_newline": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        try await until("partial inserted") { keyboard.model.refresh(); return field.text == "Alpha phrase." }
        microphone.feed()
        try await stop(keyboard)
        XCTAssertEqual(field.text, "Alpha phrase.\n\nBeta tail.")
        XCTAssertEqual(field.insertions, 2)
    }

    func testLaidOutRemainderKeepsItsLeadingParagraphBreak() async throws {
        try await control("config", ["partial": true, "error": true, "upload_success": true, "upload_list": true, "layout_paragraph": true])
        for key in [Shared.Key.layout, Shared.Key.layoutApps, Shared.Key.layoutNotes] { Shared.defaults.removeObject(forKey: key) }
        let (keyboard, field) = keyboard()
        try await first(keyboard, host: "com.apple.mobilemail")
        try await until("partial inserted") { keyboard.model.refresh(); return field.text == "Alpha phrase." }
        microphone.feed()
        try await stop(keyboard)
        XCTAssertEqual(field.text, "Alpha phrase.\n\nI want:\n- apples\n- pears\n- plums")
        XCTAssertEqual(field.insertions, 2)
    }

    func testInsertableKeepsALeadingBreak() {
        XCTAssertEqual(Shared.insertable(" Beta tail. \n"), "Beta tail.")
        XCTAssertEqual(Shared.insertable("\n\n- apples\n- pears\n"), "\n\n- apples\n- pears")
        XCTAssertEqual(Shared.insertable(" \n- item"), "\n- item")
        XCTAssertEqual(Shared.insertable("  two spaces"), " two spaces", "one leading space goes")
    }

    func testUploadRecoveryWithoutInsertedPhraseTypesTheWholeTranscriptOnce() async throws {
        try await control("config", ["partial": true, "error": true, "upload_success": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        hide(keyboard) // the phrase streams while no field can take it
        try await until("partial received") { Shared.readPartials().count == 1 }
        microphone.feed()
        try await stop(keyboard)
        XCTAssertEqual(field.insertions, 0, "the hidden keyboard typed nothing")
        show(keyboard)
        keyboard.model.refresh()
        XCTAssertEqual(field.text, "Alpha phrase. Beta tail.")
        XCTAssertEqual(field.insertions, 1, "the unconfirmed phrase is withdrawn, not typed before the full text")
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")?["recovery"] as? String, "full")
    }

    func testUploadRecoveryWhoseTextDiffersInTheInsertedPartTypesTheRemainderOnce() async throws {
        try await control("config", ["partial": true, "error": true, "upload_success": true, "upload_variant": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        try await until("partial inserted") { keyboard.model.refresh(); return field.text == "Alpha phrase." }
        microphone.feed()
        try await stop(keyboard)
        // The upload spelled the inserted part "Alpha phrase," (punctuation differs): no second
        // copy of it, and the tail is not lost.
        XCTAssertEqual(field.text, "Alpha phrase. beta tail.")
        XCTAssertEqual(field.insertions, 2)
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")?["recovery"] as? String, "normalised-prefix")
    }

    /// The Notes screen's Dictate button (no keyboard session): a cold launch with the server set
    /// must stream like a keyboard dictation, not upload the recording at the end.
    func testColdLaunchInAppDictationStreams() async throws {
        try await control("config", [:])
        UserDefaults.standard.removeObject(forKey: "diagnostics.lastDictation")
        app.toggleNote()
        try await until("in-app capture started") { self.app.state == .recording }
        microphone.feed()
        try await recorded("start")
        app.toggleNote()
        try await until("in-app capture completed") { self.app.state == .idle || self.app.state == .error }
        let note = UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")
        XCTAssertEqual(note?["path"] as? String, "stream", "\(note ?? [:])")
        XCTAssertNil(note?["streamSkipped"], "\(note ?? [:])")
    }

    func testKeyboardDictationStreams() async throws {
        try await control("config", [:])
        UserDefaults.standard.removeObject(forKey: "diagnostics.lastDictation")
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        try await stop(keyboard)
        let note = UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")
        XCTAssertEqual(note?["path"] as? String, "stream", "\(note ?? [:])")
        XCTAssertNil(note?["streamSkipped"])
        XCTAssertEqual(field.insertions, 1)
    }

    /// `OperatorApp.init` registers the Stream text default on the app-group suite; a cold launch
    /// without a stored value must read it as on.
    func testStreamPhrasesRegisteredDefaultAppliesToTheSharedSuite() {
        let suite = UserDefaults(suiteName: Shared.appGroup)!
        suite.removeObject(forKey: Shared.Key.streamPhrases)
        XCTAssertFalse(suite.bool(forKey: Shared.Key.streamPhrases))
        suite.register(defaults: [Shared.Key.streamPhrases: true])
        XCTAssertTrue(suite.bool(forKey: Shared.Key.streamPhrases), "registered default on the suite instance")
        XCTAssertTrue(UserDefaults(suiteName: Shared.appGroup)!.bool(forKey: Shared.Key.streamPhrases), "and on another instance of the same suite")
        suite.set(true, forKey: Shared.Key.streamPhrases)
    }

    /// Paragraphs and lists: a keyboard dictation from Mail (a chosen app by default) asks the
    /// server for the layout, and the server's answer is noted.
    func testKeyboardDictationFromMailAsksForLayout() async throws {
        try await control("config", [:])
        for key in [Shared.Key.layout, Shared.Key.layoutApps, Shared.Key.layoutNotes] { Shared.defaults.removeObject(forKey: key) }
        let (keyboard, _) = keyboard()
        try await first(keyboard, host: "com.apple.mobilemail")
        try await stop(keyboard)
        let starts = try await records().filter { $0["event"] as? String == "start" }
        XCTAssertEqual(starts.last?["layout"] as? Bool, true, "\(starts)")
        XCTAssertEqual(starts.last?["style"] as? String, "message", "text for another app is laid out as a message")
        let note = UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")
        XCTAssertEqual(note?["layout"] as? Bool, true)
        XCTAssertEqual(note?["laidOut"] as? Bool, true, "the fixture echoes the request")
    }

    func testKeyboardDictationFromAnotherAppAsksForNoLayout() async throws {
        try await control("config", [:])
        for key in [Shared.Key.layout, Shared.Key.layoutApps, Shared.Key.layoutNotes] { Shared.defaults.removeObject(forKey: key) }
        let (keyboard, _) = keyboard()
        try await first(keyboard, host: "com.example.notmail")
        try await stop(keyboard)
        let starts = try await records().filter { $0["event"] as? String == "start" }
        XCTAssertNil(starts.last?["layout"] as? Bool, "\(starts)")
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")?["layout"] as? Bool, false)
        // The setting decides: Everywhere covers any host, Off none, and notes follow their own switch.
        Shared.defaults.set("everywhere", forKey: Shared.Key.layout)
        XCTAssertTrue(Shared.wantsLayout(host: "com.example.notmail", note: false))
        Shared.defaults.set("off", forKey: Shared.Key.layout)
        XCTAssertFalse(Shared.wantsLayout(host: "com.apple.mobilemail", note: false))
        Shared.defaults.set("apps", forKey: Shared.Key.layout)
        Shared.defaults.set(["com.example.notmail"], forKey: Shared.Key.layoutApps)
        XCTAssertTrue(Shared.wantsLayout(host: "com.example.notmail", note: false))
        XCTAssertFalse(Shared.wantsLayout(host: "com.apple.mobilemail", note: false))
        XCTAssertTrue(Shared.wantsLayout(host: Shared.appBundleID, note: true))
        Shared.defaults.set(false, forKey: Shared.Key.layoutNotes)
        XCTAssertFalse(Shared.wantsLayout(host: Shared.appBundleID, note: true))
        for key in [Shared.Key.layout, Shared.Key.layoutApps, Shared.Key.layoutNotes] { Shared.defaults.removeObject(forKey: key) }
    }

    /// The layout follows the app of each dictation: Mail, then Messages in the same session
    /// (the keyboard's request names its app), then Mail again.
    func testLayoutFollowsTheAppOfEachDictation() async throws {
        try await control("config", [:])
        for key in [Shared.Key.layout, Shared.Key.layoutApps, Shared.Key.layoutNotes] { Shared.defaults.removeObject(forKey: key) }
        let (keyboard, _) = keyboard()
        try await first(keyboard, host: "com.apple.mobilemail")
        try await stop(keyboard)
        // A stale request value from an earlier dictation must not name this one's app.
        Shared.defaults.set(["at": 1.0, "host": "com.apple.mobilemail"], forKey: Shared.Key.request)
        keyboard.model.host = "com.apple.MobileSMS"
        try await next(keyboard)
        try await stop(keyboard)
        keyboard.model.host = "com.apple.mobilemail"
        try await next(keyboard)
        try await stop(keyboard)
        let starts = try await records().filter { $0["event"] as? String == "start" }.map { $0["layout"] as? Bool }
        XCTAssertEqual(starts, [true, nil, true], "\(starts)")
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")?["host"] as? String, "com.apple.mobilemail")
    }

    /// A Start takes only a request newer than the last one handled, read whole: a cached pair of
    /// the previous request that matches itself is not taken, the newer pair that shows during
    /// the retries is, and a time whose request has not shown names no app.
    func testStartTakesOnlyAFreshRequest() async {
        Shared.defaults.set(1.0, forKey: Shared.Key.requestedAt)
        Shared.defaults.set(["at": 1.0, "host": "com.apple.mobilemail"], forKey: Shared.Key.request)
        let stale = await Dictation.freshRequest(after: 1.0)
        XCTAssertNil(stale, "the last handled request is not a new one")
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            Shared.defaults.set(["at": 2.0, "host": "com.apple.MobileSMS"], forKey: Shared.Key.request)
            Shared.defaults.set(2.0, forKey: Shared.Key.requestedAt)
        }
        let fresh = await Dictation.freshRequest(after: 1.0)
        XCTAssertEqual(fresh?.at, 2.0)
        XCTAssertEqual(fresh?.host, "com.apple.MobileSMS", "the newer request's app, not the cached one")
        Shared.defaults.set(3.0, forKey: Shared.Key.requestedAt)
        let late = await Dictation.freshRequest(after: 2.0)
        XCTAssertNil(late, "a time whose request has not shown")
        Shared.defaults.set(["at": 4.0, "host": ""], forKey: Shared.Key.request)
        Shared.defaults.set(4.0, forKey: Shared.Key.requestedAt)
        let unknown = await Dictation.freshRequest(after: 3.0)
        XCTAssertEqual(unknown?.at, 4.0)
        XCTAssertNil(unknown?.host, "a request without an app")
        Shared.defaults.removeObject(forKey: Shared.Key.request)
        Shared.defaults.set(0.0, forKey: Shared.Key.requestedAt)
    }

    func testInAppNoteAsksForLayoutByDefault() async throws {
        try await control("config", [:])
        Shared.defaults.removeObject(forKey: Shared.Key.layoutNotes)
        app.toggleNote()
        try await until("in-app capture started") { self.app.state == .recording }
        microphone.feed()
        try await recorded("start")
        app.toggleNote()
        try await until("in-app capture completed") { self.app.state == .idle || self.app.state == .error }
        let starts = try await records().filter { $0["event"] as? String == "start" }
        XCTAssertEqual(starts.last?["layout"] as? Bool, true)
        XCTAssertEqual(starts.last?["style"] as? String, "note", "a note is laid out as a note")
        let note = UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")
        XCTAssertEqual(note?["laidOut"] as? Bool, true)
        XCTAssertEqual(note?["serverLayoutRequested"] as? Bool, true)
        XCTAssertEqual(note?["layoutStyle"] as? String, "note")
    }

    /// A layout that ran and left the text as it was is recorded as such: requested, not laid out.
    func testUnchangedLayoutIsNotRecordedAsLaidOut() async throws {
        try await control("config", ["layout_unchanged": true])
        Shared.defaults.removeObject(forKey: Shared.Key.layoutNotes)
        app.toggleNote()
        try await until("in-app capture started") { self.app.state == .recording }
        microphone.feed()
        try await recorded("start")
        app.toggleNote()
        try await until("in-app capture completed") { self.app.state == .idle || self.app.state == .error }
        let note = UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")
        XCTAssertEqual(note?["laidOut"] as? Bool, false)
        XCTAssertEqual(note?["serverLayoutRequested"] as? Bool, true)
    }

    func testRecoveredRemainder() {
        XCTAssertEqual(Dictation.recoveredRemainder(transcript: "Alpha phrase. Beta tail.", acknowledged: "").text, "Alpha phrase. Beta tail.")
        XCTAssertEqual(Dictation.recoveredRemainder(transcript: "Alpha phrase. Beta tail.", acknowledged: "Alpha phrase.").text, "Beta tail.")
        XCTAssertEqual(Dictation.recoveredRemainder(transcript: "alpha phrase, beta tail", acknowledged: "Alpha phrase.").text, "beta tail")
        XCTAssertEqual(Dictation.recoveredRemainder(transcript: "Alpha phrase.", acknowledged: "Alpha phrase.").text, "")
        let none = Dictation.recoveredRemainder(transcript: "Something else entirely.", acknowledged: "Alpha phrase.")
        XCTAssertEqual(none.text, "Something else entirely.", "no match: the full transcript rather than a silent drop")
        XCTAssertEqual(none.how, "full-no-match")
        let partial = Dictation.recoveredRemainder(transcript: "Alpha sentence. Beta tail.", acknowledged: "Alpha phrase.")
        XCTAssertEqual(partial.text, "sentence. Beta tail.")
        XCTAssertEqual(partial.how, "normalised-partial")
    }

    func testPartialDuplicateThenFinalTailInsertsOnce() async throws {
        try await control("config", ["partial": true, "duplicate_partial": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        hide(keyboard)
        try await until("partial received") { Shared.readPartials().count == 1 }
        // Fixture sends both frames together; receive loop must discard the duplicate.
        try await Task.sleep(for: .milliseconds(100))
        microphone.feed()
        try await stop(keyboard)
        XCTAssertEqual(field.insertions, 0, "the hidden keyboard typed nothing")
        show(keyboard) // both partials and final exist before the first visible refresh
        keyboard.model.refresh()
        XCTAssertEqual(field.text, "Alpha phrase. Beta tail.")
        XCTAssertEqual(field.insertions, 2)
    }

    /// The session ends while a dictation waits for its final: the request is kept, so its final
    /// is typed once, and only then can a new recording start; nothing of the old one reaches it.
    func testEndedSessionFinishesItsRequestBeforeTheNextRecording() async throws {
        try await control("config", ["hold": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        keyboard.model.stopDictation()
        try await until("old transcribing") { self.app.state == .transcribing }
        app.endSession()
        XCTAssertEqual(app.state, .transcribing, "the stopped dictation is still pending")
        try await control("release")
        try await until("old final typed") { keyboard.model.refresh(); return field.insertions == 1 }
        XCTAssertEqual(app.state, .idle)
        try await first(keyboard)
        try await Task.sleep(for: .milliseconds(100))
        keyboard.model.refresh()
        XCTAssertEqual(app.state, .recording, "the new recording runs")
        XCTAssertEqual(field.insertions, 1, "nothing of the old request reaches the new one")
        app.endSession()
    }

    func testTwoSequentialDictationsUseSeparateStreamsAndInsertOnce() async throws {
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        let one = request
        try await stop(keyboard)
        XCTAssertEqual(field.text, "Fixture dictation 1")
        try await next(keyboard)
        try await stop(keyboard)
        XCTAssertEqual(field.text, "Fixture dictation 1 Fixture dictation 2")
        keyboard.model.refresh()
        Signal.changed.post()
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 2)
        let events = try await settled(succeeded: [one, request])
        XCTAssertEqual(events.filter { $0["event"] as? String == "result" }.count, 2)
        XCTAssertEqual(events.filter { $0["event"] as? String == "stop" }.compactMap { $0["samples"] as? Int }, [6400, 6400])
        XCTAssertEqual(microphone.starts, 1, "same background microphone session")
        let spans = UserDefaults.standard.dictionary(forKey: "diagnostics.lastDictation")!
        for key in ["captureCloseMs", "stopToReceiptMs", "stopToPublicationMs", "flushStartedFromStopMs",
                    "flushEnqueuedFromStopMs", "stopSendCompletedFromStopMs", "finalReceivedFromStopMs"] {
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(spans[key] as? Double), 0, key)
        }
        let insert = try XCTUnwrap(Shared.defaults.dictionary(forKey: "diagnostics.lastInsertion"))
        XCTAssertEqual(Set(insert.keys), Set(["publicationToInsertionRequestMs", "proxyCallMs", "resultID"]))
        XCTAssertEqual(insert["resultID"] as? String, Shared.readResult()?.id)
        for key in ["publicationToInsertionRequestMs", "proxyCallMs"] {
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(insert[key] as? Double), 0, key)
        }
        // Both dictations are in the rolling list, the keyboard's insertion merged into the last.
        try await until("insertion merged into the recent list", timeout: 4) {
            let recent = UserDefaults.standard.array(forKey: DictationLog.recentKey) as? [[String: Any]] ?? []
            return recent.count >= 2 && recent.last?["resultID"] as? String == Shared.readResult()?.id
                && recent.last?["publicationToInsertionRequestMs"] != nil
        }
        let recent = try XCTUnwrap(UserDefaults.standard.array(forKey: DictationLog.recentKey) as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(recent.count, 2)
        XCTAssertLessThanOrEqual(recent.count, DictationLog.limit)
        let last = try XCTUnwrap(recent.last)
        for key in ["tapToStopMs", "captureCloseMs", "socketOpenMs", "readyMs", "lastAudioSentFromStopMs",
                    "stopSendCompletedFromStopMs", "finalReceivedFromStopMs", "stopToPublicationMs", "stopToInsertionRequestMs"] {
            XCTAssertNotNil(last[key] as? Double, "\(key) in \(last)")
        }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(last["tapToStopMs"] as? Double), 0)
        print("EVIDENCE sequential: two 6400-sample requests, two server results, two field insertions")
    }

    func testHiddenControllerMustNotConsumeSecondResultBeforeVisibleKeyboard() async throws {
        let (old, disconnectedField) = keyboard()
        try await first(old)
        let one = request
        try await stop(old)
        hide(old)
        disconnectedField.connected = false // UIKit may retain a proxy that no longer inserts.
        let (visible, field) = keyboard()
        try await next(visible)
        // Retain both controllers while UIKit disconnects their host fields.
        hide(visible)
        field.connected = false
        try await stop(visible)
        XCTAssertNotNil(Shared.readResult())
        old.model.refresh() // retained Darwin observer/queued timer must not acknowledge it
        XCTAssertNotEqual(Shared.defaults.string(forKey: "keyboard.insertedID"), Shared.readResult()?.id)
        field.connected = true
        show(visible)
        visible.model.refresh()
        XCTAssertEqual(field.text, "Fixture dictation 2")
        XCTAssertEqual(disconnectedField.dropped, 0)
        XCTAssertEqual(field.dropped, 0)
        let events = try await settled(succeeded: [one, request])
        XCTAssertEqual(events.filter { $0["event"] as? String == "result" }.count, 2)
        print("EVIDENCE hidden: visible inserts=\(field.insertions), hidden dropped=\(disconnectedField.dropped + field.dropped)")
    }

    func testDelayedResultWhileHiddenIsDeliveredOnReappearance() async throws {
        try await control("config", ["hold": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        keyboard.model.stopDictation()
        try await until("transcribing") { self.app.state == .transcribing }
        hide(keyboard)
        field.connected = false
        try await control("release")
        try await until("result published") { self.app.state == .idle }
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 0)
        XCTAssertEqual(field.dropped, 0)
        field.connected = true
        show(keyboard)
        XCTAssertEqual(field.text, "Fixture dictation 1")
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 1)
    }

    func testCancelThenNextDictation() async throws {
        let (keyboard, field) = keyboard()
        try await first(keyboard, streams: false)
        let cancelled = request
        keyboard.model.cancelDictation() // at once: the stream may not have connected
        try await until("cancel completed") { self.app.state == .idle }
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 0)
        try await next(keyboard)
        try await stop(keyboard)
        XCTAssertEqual(field.insertions, 1)
        let events = try await settled(succeeded: [request], cancelled: [cancelled])
        XCTAssertEqual(events.filter { $0["event"] as? String == "result" }.count, 1)
        let stream = try XCTUnwrap(events.first { $0["event"] as? String == "result" }?["id"] as? Int)
        XCTAssertEqual(field.text, "Fixture dictation \(stream)", "the inserted text is the next stream's")
    }

    /// Cancelled while its socket is still opening: the next stream does not wait for it, and the
    /// late handshake of the cancelled one, during the next recording, changes nothing.
    func testCancelBeforeTheSocketOpensThenNextDictation() async throws {
        let cancelled = request + 1
        try await control("config", ["hold_upgrade": cancelled])
        let (keyboard, field) = keyboard()
        try await first(keyboard, streams: false)
        XCTAssertEqual(request, cancelled)
        try await recorded("upgrade")
        keyboard.model.cancelDictation()
        try await until("cancel completed") { self.app.state == .idle }
        try await next(keyboard)
        try await control("release_upgrade")
        try await recorded("closed", request: cancelled)
        keyboard.model.refresh()
        XCTAssertEqual(app.state, .recording, "the late handshake does not end the next recording")
        XCTAssertEqual(field.insertions, 0)
        try await stop(keyboard)
        XCTAssertEqual(field.insertions, 1)
        let events = try await settled(succeeded: [request], cancelled: [cancelled])
        XCTAssertFalse(events.contains { $0["request"] as? Int == cancelled && $0["event"] as? String == "start" })
        let stream = try XCTUnwrap(events.first { $0["event"] as? String == "result" }?["id"] as? Int)
        XCTAssertEqual(field.text, "Fixture dictation \(stream)")
    }

    /// The app can type a result before the fixture recorded that it sent it. The gate holds the
    /// record there: a snapshot has no result yet, and the settled records have exactly one.
    func testResultCountWaitsForTheDelayedRecord() async throws {
        try await control("config", ["hold_record": request + 2]) // the one after the cancelled
        let (keyboard, field) = keyboard()
        try await first(keyboard, streams: false)
        let cancelled = request
        keyboard.model.cancelDictation()
        try await until("cancel completed") { self.app.state == .idle }
        try await next(keyboard)
        try await stop(keyboard)
        XCTAssertEqual(field.insertions, 1, "sent and typed while its record is held")
        let held = try await records()
        XCTAssertFalse(held.contains { $0["event"] as? String == "result" })
        XCTAssertNotEqual(streamViolations(held, succeeded: [request], cancelled: [cancelled]), [])
        try await control("release_record")
        let events = try await settled(succeeded: [request], cancelled: [cancelled])
        XCTAssertEqual(events.filter { $0["event"] as? String == "result" }.count, 1)
        XCTAssertEqual(field.insertions, 1)
    }

    /// Two results sent and typed in order can be recorded in the other order. The gate holds the
    /// first record until the second is there: both streams still count, each exactly once.
    func testResultsRecordedInReverseOrderCountOnceEach() async throws {
        try await control("config", ["hold_record": request + 1])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        let one = request
        try await stop(keyboard)
        XCTAssertEqual(field.insertions, 1)
        try await next(keyboard)
        try await stop(keyboard)
        XCTAssertEqual(field.insertions, 2)
        let held = try await recorded("result")
        XCTAssertEqual(results(held).map(\.request), [request], "the first record is still held")
        XCTAssertNotEqual(streamViolations(held, succeeded: [one, request]), [])
        try await control("release_record")
        let recorded = results(try await settled(succeeded: [one, request]))
        XCTAssertEqual(recorded.map(\.request), [request, one])
        // The typed order is the request order, whatever the order of the records.
        XCTAssertEqual(field.text, recorded.reversed().map { "Fixture dictation \($0.stream)" }.joined(separator: " "))
        XCTAssertEqual(field.insertions, 2)
    }

    private func results(_ events: [[String: Any]]) -> [(request: Int, stream: Int)] {
        events.filter { $0["event"] as? String == "result" }.map { ($0["request"] as? Int ?? 0, $0["id"] as? Int ?? 0) }
    }

    func testStreamContractRejectsMissingStaleAndDuplicateEvents() {
        func stream(_ request: Int, _ names: [String], id: Int, samples: Int = 6400) -> [[String: Any]] {
            names.map { $0 == "stop" ? ["event": $0, "request": request, "id": id, "samples": samples, "expected": samples]
                : ["event": $0, "request": request, "id": id] }
        }
        let whole = ["upgrade", "connect", "start", "stop", "result", "closed"]
        let one = stream(1, whole, id: 1), two = stream(2, whole, id: 2)
        XCTAssertEqual(streamViolations(one + two, succeeded: [1, 2]), [])
        XCTAssertEqual(streamViolations(Array(one.prefix(4) + two + one.suffix(2)), succeeded: [1, 2]), [], "the first result recorded last")
        XCTAssertNotEqual(streamViolations(two + one, succeeded: [1, 2]), [], "stops out of order")
        XCTAssertNotEqual(streamViolations(Array(one.prefix(4) + two + two.suffix(2) + one.suffix(1)), succeeded: [1, 2]), [],
                          "a second result does not stand in for the first")
        XCTAssertEqual(streamViolations(two, succeeded: [2], cancelled: [1]), [], "a cancelled stream may never connect")
        XCTAssertEqual(streamViolations(stream(1, ["upgrade", "disconnect", "closed"], id: 1) + two, succeeded: [2], cancelled: [1]), [])
        let rejected: [(String, [[String: Any]])] = [
            ("missing result", stream(2, ["upgrade", "connect", "start", "stop", "closed"], id: 2)),
            ("duplicate result", stream(2, ["upgrade", "connect", "start", "stop", "result", "result", "closed"], id: 2)),
            ("result of the cancelled stream", one),
            ("results of both streams", one + two),
            ("result of an unknown request", two + stream(3, ["result"], id: 3)),
            ("failed stream", stream(2, ["upgrade", "connect", "disconnect", "closed"], id: 2)),
            ("server error", stream(2, ["upgrade", "connect", "start", "stop", "error", "closed"], id: 2)),
            ("lost samples", stream(2, whole, id: 2, samples: 3200)),
            ("two connections", stream(2, ["upgrade", "connect", "start"], id: 2) + stream(2, ["stop", "result", "closed"], id: 3)),
            ("upload", two + [["event": "upload-success", "request": 2]]),
        ]
        for (label, events) in rejected {
            XCTAssertNotEqual(streamViolations(events, succeeded: [2], cancelled: [1]), [], label)
        }
    }

    func testServerErrorThenRetry() async throws {
        try await control("config", ["error": true])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        try await stop(keyboard)
        XCTAssertEqual(app.state, .error)
        XCTAssertEqual(field.insertions, 0)
        try await control("config")
        try await next(keyboard)
        try await stop(keyboard)
        XCTAssertEqual(app.state, .idle)
        XCTAssertEqual(field.insertions, 1)
    }

    func testHiddenPartialsWaitForVisibleTarget() async throws {
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        hide(keyboard)
        field.connected = false
        // A persisted phrase is the real app-to-keyboard boundary; no fake insertion driver.
        Shared.writePartials([Shared.Partial(seq: 1, text: "Synthetic phrase", language: "en")])
        Shared.commit()
        keyboard.model.refresh()
        XCTAssertEqual(field.dropped, 0)
        field.connected = true
        show(keyboard)
        XCTAssertEqual(field.text, "Synthetic phrase")
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 1)
        keyboard.model.cancelDictation()
        try await until("cancel completed") { self.app.state == .idle }
    }

    func testCancelledRequestDoesNotInsertLatePartials() async throws {
        let (keyboard, field) = keyboard()
        try await first(keyboard, streams: false)
        keyboard.model.cancelDictation()
        try await until("cancel completed") { self.app.state == .idle }
        Shared.writePartials([Shared.Partial(seq: 1, text: "Cancelled phrase", language: "en")])
        Shared.commit()
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 0)
    }

    func testHiddenErrorWaitsForVisibleKeyboardThenRetry() async throws {
        try await control("config", ["error": true, "hold": true])
        let (old, field) = keyboard()
        try await first(old)
        old.model.stopDictation()
        try await until("transcribing") { self.app.state == .transcribing }
        hide(old)
        field.connected = false
        try await control("release")
        try await until("error published") { self.app.state == .error }
        old.model.refresh() // a queued callback cannot acknowledge the hidden error
        XCTAssertGreaterThan(Shared.defaults.double(forKey: Shared.Key.requestedAt), 0)
        let (visible, nextField) = keyboard()
        XCTAssertNotNil(visible.model.notice)
        try await control("config")
        try await next(visible)
        try await stop(visible)
        XCTAssertEqual(nextField.insertions, 1)
        XCTAssertEqual(field.dropped, 0)
    }

    func testCancelledPhraseCannotReviveDuringNextStartSignal() async throws {
        let (keyboard, field) = keyboard()
        try await first(keyboard, streams: false)
        keyboard.model.cancelDictation()
        try await until("cancel completed") { self.app.state == .idle }
        Shared.writePartials([Shared.Partial(seq: 1, text: "Cancelled phrase", language: "en")])
        Shared.commit()
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 0)
        try newRequest()
        keyboard.model.micTapped()
        // Read before the queued Darwin start reaches the app and resets its partial epoch.
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 0, "old phrase must not belong to the new request")
        try await until("next capture started") { self.app.state == .recording }
        keyboard.model.refresh()
        microphone.feed()
        try await recorded("start")
        try await stop(keyboard)
        XCTAssertEqual(field.insertions, 1)
        XCTAssertFalse(field.text.contains("Cancelled phrase"))
    }

    func testStaleAndDuplicateResult() async throws {
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        try await stop(keyboard)
        var old = try XCTUnwrap(Shared.readResult())
        old.id = UUID().uuidString // an older result this extension never acknowledged
        try newRequest()
        keyboard.model.micTapped()
        // Read while still idle, before the queued Start reaches the app. A stale timestamp
        // must not consume the new request, even when the old ID is not in insertedID.
        Shared.writeResult(old)
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 1)
        XCTAssertGreaterThan(Shared.defaults.double(forKey: Shared.Key.requestedAt), 0)
        try await until("next capture started") { self.app.state == .recording }
        keyboard.model.refresh()
        microphone.feed()
        try await recorded("start")
        try await stop(keyboard)
        let latest = try XCTUnwrap(Shared.readResult())
        Shared.writeResult(latest)
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 2)
    }

    // MARK: Stream text off (quiet): the audio streams, nothing is typed until the stop

    private func quietKeyboard(host: String = Shared.appBundleID) async throws -> (KeyboardViewController, TestField) {
        Shared.defaults.set(false, forKey: Shared.Key.streamPhrases)
        let (keyboard, field) = keyboard()
        try await first(keyboard, host: host)
        // The audio reaches the server; the keyboard must still type nothing.
        for _ in 0..<5 {
            keyboard.model.refresh()
            try await Task.sleep(for: .milliseconds(60))
        }
        XCTAssertEqual(field.text, "", "Stream text off: nothing is typed while recording")
        XCTAssertEqual(field.insertions, 0)
        XCTAssertTrue(Shared.readPartials().isEmpty, "no phrase is handed to the keyboard")
        microphone.feed()
        return (keyboard, field)
    }

    /// Stream text off: the stream asks for no phrase, and the whole-recording
    /// result is typed once, when it arrives; nothing is typed before it.
    func testQuietDictationTypesTheWholeRecordingText() async throws {
        try await control("config", ["partial": true, "hold_final": true])
        let (keyboard, field) = try await quietKeyboard()
        let starts = try await records().filter { $0["event"] as? String == "start" }
        XCTAssertEqual(starts.last?["live"] as? Bool, false, "the stream says nothing is typed live")
        keyboard.model.stopDictation()
        try await Task.sleep(for: .milliseconds(300))
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 0, "nothing is typed before the whole-recording result")
        XCTAssertEqual(app.state, .transcribing)
        try await control("release_final")
        try await until("whole text typed") { keyboard.model.refresh(); return field.text == "Alpha phrase. Beta tail." }
        try await Task.sleep(for: .milliseconds(200))
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 1, "one insert")
        let events = try await records()
        XCTAssertFalse(events.contains { ["partial", "tail"].contains($0["event"] as? String) }, "no phrase and no tail")
        let note = UserDefaults.standard.dictionary(forKey: DictationLog.lastKey)
        XCTAssertEqual(note?["quiet"] as? Bool, true)
        XCTAssertEqual(note?["path"] as? String, "stream")
        XCTAssertEqual(note?["quietSource"] as? String, "final")
        XCTAssertNil(note?["tailFirst"])
    }

    /// Paragraphs and lists with Stream text off: the server lays the whole recording out, and
    /// that is what is typed.
    func testQuietDictationTypesTheServersLaidOutWholeText() async throws {
        try await control("config", ["partial": true])
        for key in [Shared.Key.layout, Shared.Key.layoutApps, Shared.Key.layoutNotes] { Shared.defaults.removeObject(forKey: key) }
        let (keyboard, field) = try await quietKeyboard(host: "com.apple.mobilemail")
        try await stop(keyboard)
        try await until("whole text typed") { keyboard.model.refresh(); return field.insertions == 1 }
        XCTAssertEqual(field.text, "Alpha phrase:\n- beta\n- tail")
    }

    /// A server from builds 37 to 43 still sends phrases and a joined early tail to a quiet stream:
    /// the app ignores both and types only the whole-recording result.
    func testQuietDictationIgnoresAnOlderServersEarlyText() async throws {
        try await control("config", ["partial": true, "old_quiet": true])
        Shared.defaults.set(false, forKey: Shared.Key.streamPhrases)
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        try await recorded("partial")
        microphone.feed()
        try await stop(keyboard)
        try await until("whole text typed") { keyboard.model.refresh(); return field.insertions == 1 }
        XCTAssertEqual(field.text, "Alpha phrase. Beta tail.", "not the early text with its stray closing")
        try await Task.sleep(for: .milliseconds(200))
        keyboard.model.refresh()
        XCTAssertEqual(field.insertions, 1)
    }

    /// 4. Stream text off on a server from builds 37 to 43, which still sends phrases: an empty
    /// whole-recording result types nothing and says so; the phrases are never typed.
    func testQuietDictationIgnoresAnOlderServersPhrasesWhenTheResultIsEmpty() async throws {
        try await control("config", ["partial": true, "old_quiet": true, "final_text": ""])
        Shared.defaults.set(false, forKey: Shared.Key.streamPhrases)
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        try await recorded("partial")
        microphone.feed()
        try await stop(keyboard)
        try await Task.sleep(for: .milliseconds(200))
        keyboard.model.refresh()
        XCTAssertEqual(app.state, .error, "No words came back")
        XCTAssertEqual(field.insertions, 0, "the older server's phrase is not typed")
        XCTAssertEqual(field.text, "")
    }

    /// A server without the early tail at all: the final result is typed, once.
    func testQuietDictationOnAServerWithoutTheTailMessage() async throws {
        try await control("config", ["partial": true, "old_server": true])
        let (keyboard, field) = try await quietKeyboard()
        try await stop(keyboard)
        try await until("whole text typed") { keyboard.model.refresh(); return field.insertions == 1 }
        XCTAssertEqual(field.text, "Alpha phrase. Beta tail.")
        let note = UserDefaults.standard.dictionary(forKey: DictationLog.lastKey)
        XCTAssertEqual(note?["quietSource"] as? String, "final")
        XCTAssertNil(note?["tailFirst"])
    }

    /// The stream fails: the kept recording is uploaded and typed once, whole.
    func testQuietDictationFallsBackToTheUploadWhenTheStreamFails() async throws {
        try await control("config", ["partial": true, "error": true, "upload_success": true])
        let (keyboard, field) = try await quietKeyboard()
        try await stop(keyboard)
        try await until("whole text typed") { keyboard.model.refresh(); return field.insertions == 1 }
        XCTAssertEqual(field.text, "Alpha phrase. Beta tail.")
        let events = try await records()
        XCTAssertEqual(events.filter { $0["event"] as? String == "upload-success" }.count, 1)
        let note = UserDefaults.standard.dictionary(forKey: DictationLog.lastKey)
        XCTAssertEqual(note?["path"] as? String, "upload")
        XCTAssertEqual(note?["recovery"] as? String, "full")
        XCTAssertNotNil(note?["uploadEndFromStopMs"] as? Double, "upload metrics: \(note ?? [:])")
        XCTAssertNotNil(note?["uploadFirstByteFromStopMs"] as? Double)
    }

    /// The socket cannot connect at all (nothing listens): the upload is the fallback.
    func testQuietDictationUploadsWhenTheStreamCannotConnect() async throws {
        try await control("config", ["upload_success": true, "refuse_stream": true])
        Shared.defaults.set(false, forKey: Shared.Key.streamPhrases)
        let (keyboard, field) = keyboard()
        try await first(keyboard, streams: false)
        try await stop(keyboard)
        XCTAssertEqual(field.text, "Alpha phrase. Beta tail.")
        XCTAssertEqual(field.insertions, 1)
        XCTAssertEqual(UserDefaults.standard.dictionary(forKey: DictationLog.lastKey)?["path"] as? String, "upload")
        let events = try await records()
        XCTAssertTrue(events.contains { $0["event"] as? String == "stream-refused" })
        XCTAssertEqual(events.filter { $0["event"] as? String == "upload-success" }.count, 1)
    }

    // MARK: In-app notes: saved from the whole-recording result

    /// A fresh app on its own notes file, for a note started with the Operator button.
    private func noteApp(streamText: Bool, layout: Bool?) -> NotesStore {
        Shared.defaults.set(streamText, forKey: Shared.Key.streamPhrases)
        if let layout { Shared.defaults.set(layout, forKey: Shared.Key.layoutNotes) } else { Shared.defaults.removeObject(forKey: Shared.Key.layoutNotes) }
        let store = NotesStore(file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        app.endSession()
        app = Dictation(notes: store, recorder: microphone)
        return store
    }

    /// Records a note with one phrase (when the fixture sends one) and taps stop.
    private func recordNote(phrase: Bool = true) async throws {
        app.toggleNote()
        try await until("in-app capture started") { self.app.state == .recording }
        microphone.feed()
        if phrase { try await recorded("partial") } else { try await recorded("start") }
        microphone.feed()
        app.toggleNote()
    }

    private var lastDictation: [String: Any] { UserDefaults.standard.dictionary(forKey: DictationLog.lastKey) ?? [:] }

    /// Stream text on: the phrase shows in the note while you talk; the tail does not change it.
    /// The note is then the whole-recording result (laid out as a note), and no second note.
    func testNoteIsSavedFromTheWholeRecordingResult() async throws {
        try await control("config", ["partial": true, "hold_final": true, "final_text": "Alpha phrase, beta tail."])
        let store = noteApp(streamText: true, layout: nil)
        app.toggleNote()
        try await until("in-app capture started") { self.app.state == .recording }
        microphone.feed()
        try await until("live note text") { store.notes.first?.text == "Alpha phrase." }
        microphone.feed()
        let starts = try await records().filter { $0["event"] as? String == "start" }
        XCTAssertNotEqual(starts.last?["live"] as? Bool, false, "Stream text on: the note shows its phrases")
        XCTAssertEqual(starts.last?["style"] as? String, "note")
        app.toggleNote()
        try await recorded("tail")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(app.state, .transcribing, "the note waits for the whole-recording result")
        XCTAssertEqual(store.notes.first?.text, "Alpha phrase.", "the tail does not change the note")
        try await control("release_final")
        try await until("note saved from the result") { self.app.state == .idle && store.notes.first?.text == "Alpha phrase, beta tail." }
        XCTAssertEqual(store.notes.count, 1, "the result adds no note")
        XCTAssertNotNil(store.notes.first?.audioSeconds, "the note keeps its audio length")
        try await until("dictation timing settled") { self.lastDictation["stopToPublicationMs"] != nil }
        XCTAssertEqual(lastDictation["purpose"] as? String, "note")
        XCTAssertEqual(lastDictation["quietSource"] as? String, "final")
        XCTAssertNil(lastDictation["tailFirst"])
    }

    /// Stream text off: nothing shows while recording, no phrase is asked for; the note is the
    /// whole-recording result.
    func testQuietNoteIsTheWholeRecordingResult() async throws {
        try await control("config", ["partial": true])
        let store = noteApp(streamText: false, layout: false)
        app.toggleNote()
        try await until("in-app capture started") { self.app.state == .recording }
        microphone.feed()
        try await recorded("start")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.notes.first?.text ?? "", "", "nothing shows while recording")
        microphone.feed()
        app.toggleNote()
        try await until("in-app capture completed") { self.app.state == .idle || self.app.state == .error }
        XCTAssertEqual(store.notes.map(\.text), ["Alpha phrase. Beta tail."])
        let events = try await records()
        XCTAssertEqual(events.filter { $0["event"] as? String == "start" }.last?["live"] as? Bool, false)
        XCTAssertFalse(events.contains { ["partial", "tail"].contains($0["event"] as? String) }, "no phrase and no tail")
        XCTAssertEqual(lastDictation["path"] as? String, "stream")
        XCTAssertEqual(lastDictation["quietSource"] as? String, "final")
    }

    /// No phrase was sent (no tail message): the final result is the note, as before.
    func testNoteWithoutAPhraseIsTheFinalText() async throws {
        try await control("config", [:])
        let store = noteApp(streamText: true, layout: nil)
        try await recordNote(phrase: false)
        try await until("in-app capture completed") { self.app.state == .idle || self.app.state == .error }
        XCTAssertEqual(store.notes.count, 1)
        XCTAssertTrue(store.notes.first?.text.hasPrefix("Fixture dictation") == true, "\(store.notes.map(\.text))")
        XCTAssertEqual(lastDictation["quietSource"] as? String, "final")
        XCTAssertNil(lastDictation["tailFirst"])
    }

    /// The final text fails after the tail: the kept recording is uploaded and the note is its
    /// text. When the upload fails too, the note keeps its phrases and the tail that came, the
    /// error shows, and the editor unlocks.
    func testFailedFinalUploadsAndThenKeepsTheNotesWords() async throws {
        try await control("config", ["partial": true, "final_error": true, "upload_success": true])
        var store = noteApp(streamText: true, layout: false)
        try await recordNote()
        try await until("in-app capture completed") { self.app.state == .idle || self.app.state == .error }
        XCTAssertEqual(store.notes.map(\.text), ["Alpha phrase. Beta tail."])
        let uploads = try await records().filter { $0["event"] as? String == "upload-success" }
        XCTAssertEqual(uploads.count, 1)
        XCTAssertEqual(lastDictation["quietSource"] as? String, "upload")

        try await control("reset", ["run": run])
        try newRequest()
        try await control("config", ["partial": true, "final_error": true])
        store = noteApp(streamText: true, layout: false)
        try await recordNote()
        try await until("the error shows", timeout: 12) { self.app.state == .error }
        XCTAssertEqual(store.notes.map(\.text), ["Alpha phrase. Beta tail."], "the phrase and the tail are kept")
        XCTAssertFalse(editorLocked(try XCTUnwrap(store.notes.first?.id)), "the editor unlocks on failure")
    }

    /// The stream fails before the tail: the kept recording is uploaded and saved as the one note.
    func testNoteFallsBackToTheUploadWhenTheStreamFails() async throws {
        try await control("config", ["partial": true, "error": true, "upload_success": true])
        let store = noteApp(streamText: true, layout: false)
        try await recordNote()
        try await until("in-app capture completed") { self.app.state == .idle || self.app.state == .error }
        XCTAssertEqual(store.notes.map(\.text), ["Alpha phrase. Beta tail."])
        let events = try await records()
        XCTAssertEqual(events.filter { $0["event"] as? String == "upload-success" }.count, 1)
        XCTAssertEqual(lastDictation["path"] as? String, "upload")
        XCTAssertEqual(lastDictation["quietSource"] as? String, "upload")
    }

    /// (a) is impossible by construction: no result clears a note. An empty whole-recording
    /// result keeps the phrase the note showed.
    func testEmptyResultKeepsTheNotesPhrase() async throws {
        try await control("config", ["partial": true, "final_text": ""])
        let store = noteApp(streamText: true, layout: false)
        try await recordNote()
        try await until("in-app capture completed") { self.app.state == .idle || self.app.state == .error }
        XCTAssertEqual(store.notes.map(\.text), ["Alpha phrase."])
    }

    /// The note's editor is read only while its dictation owns it (NotesView `follow`).
    private func editorLocked(_ id: UUID) -> Bool {
        app.liveNoteID == id && (app.state == .recording || app.state == .transcribing)
    }

    /// Review of b47a9ae, 1: the keyboard session ends (its End button, or the microphone is
    /// interrupted) while a quiet dictation waits for its result. The microphone and heartbeat
    /// stop, but the request is kept: its result is typed.
    func testEndingTheSessionKeepsThePendingResult() async throws {
        try await control("config", ["partial": true, "hold_final": true])
        let (keyboard, field) = try await quietKeyboard()
        keyboard.model.stopDictation()
        try await until("transcribing") { self.app.state == .transcribing }
        app.endSession()
        XCTAssertEqual(app.state, .transcribing, "the request is still pending")
        XCTAssertFalse(Shared.sessionAlive, "the session ended")
        try await control("release_final")
        try await until("the result is typed") { keyboard.model.refresh(); return field.text == "Alpha phrase. Beta tail." }
        XCTAssertEqual(app.state, .idle)
    }

    /// Review of bff45b6, 1: a quiet dictation is stopped and the keyboard hidden before its result.
    /// Ten minutes later the session's automatic End publishes idle again. A keyboard then opened
    /// in another field must not type that old result: the 5 minutes count from its publication.
    func testAnOldResultIsNotTypedInAnotherFieldAfterTheAutomaticEnd() async throws {
        try await control("config", ["partial": true])
        let (keyboard, field) = try await quietKeyboard()
        keyboard.model.stopDictation()
        hide(keyboard)
        try await until("result published") { self.app.state == .idle && Shared.readResult() != nil }
        XCTAssertEqual(field.insertions, 0, "the hidden keyboard types nothing")
        // Ten minutes pass: the result was published 10 minutes ago, the mic tapped just before.
        var result = try XCTUnwrap(Shared.readResult())
        result.at = Date().timeIntervalSince1970 - 600
        Shared.writeResult(result)
        Shared.defaults.set(result.at - 10, forKey: Shared.Key.requestedAt)
        Shared.commit()
        app.endSession()  // the automatic End publishes idle
        let (other, otherField) = self.keyboard()
        for _ in 0..<5 {
            other.model.refresh()
            try await Task.sleep(for: .milliseconds(60))
        }
        XCTAssertEqual(otherField.text, "", "the old result is not typed in another field")
        XCTAssertEqual(otherField.insertions, 0)
    }

    /// Review of bff45b6, 2: End arrives after Stop was accepted, while the copy of the samples is
    /// still on its way. Stop owns the samples and the request: the dictation is transcribed and typed.
    func testEndWhileStopCopiesTheSamplesKeepsTheDictation() async throws {
        try await control("config", [:])
        let (keyboard, field) = keyboard()
        try await first(keyboard)
        microphone.feed()
        let hold = DispatchSemaphore(value: 0)
        microphone.holdNextEnd = hold
        keyboard.model.stopDictation()
        try await Task.sleep(for: .milliseconds(200))
        app.endSession()  // stops the microphone, which drops samples it still owns
        hold.signal()
        microphone.holdNextEnd = nil
        try await until("the dictation is typed") { keyboard.model.refresh(); return field.text.hasPrefix("Fixture dictation") }
        XCTAssertEqual(field.insertions, 1)
    }

    /// Review of ddba007, 2: Operator died while recording, with a phrase the hidden keyboard never
    /// typed. A keyboard opened in another field later does not type that phrase: a stored
    /// recording counts only while its heartbeat lives, within the 5 minutes after the tap or later.
    func testAPhraseOfADeadRecordingIsNotTypedLater() async throws {
        for tapped in [60.0, 600.0] {
            let now = Date().timeIntervalSince1970
            Shared.defaults.set(DictationState.recording.rawValue, forKey: Shared.Key.state)
            Shared.defaults.set(UUID().uuidString, forKey: Shared.Key.partialEpoch)
            Shared.writePartials([Shared.Partial(seq: 1, text: "Old phrase.", language: "en")])
            Shared.defaults.set(now - tapped, forKey: Shared.Key.requestedAt)
            Shared.defaults.set(now - tapped + 5, forKey: Shared.Key.heartbeat)  // the app died 5 s in
            Shared.commit()
            let (other, field) = keyboard()
            for _ in 0..<5 {
                other.model.refresh()
                try await Task.sleep(for: .milliseconds(60))
            }
            XCTAssertEqual(field.text, "", "the dead recording's phrase is not typed (tapped \(Int(tapped)) s ago)")
            hide(other)
        }
        Shared.defaults.set(DictationState.idle.rawValue, forKey: Shared.Key.state)
        Shared.writePartials([])
        Shared.commit()
    }

    /// Review of 1116638: Operator died while recording, with a phrase the hidden keyboard never
    /// typed. Reopened (a cold launch) within 5 minutes of the tap, it publishes idle; a keyboard
    /// then focused in another field does not type that phrase. A finished result still waiting
    /// to be typed is kept.
    func testAColdLaunchDropsAnAbandonedRecordingsPhrases() async throws {
        let now = Date().timeIntervalSince1970
        let waiting = Shared.DictationResult(id: UUID().uuidString, text: "Done.", spoken: "Done.", language: "en", at: now - 120)
        Shared.writeResult(waiting)
        Shared.defaults.set(DictationState.recording.rawValue, forKey: Shared.Key.state)
        Shared.defaults.set(UUID().uuidString, forKey: Shared.Key.partialEpoch)
        Shared.writePartials([Shared.Partial(seq: 1, text: "Old phrase.", language: "en")])
        Shared.defaults.set(now - 60, forKey: Shared.Key.requestedAt)
        Shared.defaults.set(now - 55, forKey: Shared.Key.heartbeat)  // the app died 5 s in
        Shared.commit()
        app = Dictation(notes: NotesStore(file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), recorder: microphone)
        XCTAssertEqual(Shared.readResult(), waiting, "a finished result waiting to be typed is kept")
        let (other, field) = keyboard()
        for _ in 0..<5 {
            other.model.refresh()
            try await Task.sleep(for: .milliseconds(60))
        }
        XCTAssertFalse(field.text.contains("Old phrase."), "the abandoned recording's phrase is not typed")
    }

    /// Review of b47a9ae, 3: a lock-screen Cancel that arrives after Stop does nothing: the note
    /// keeps its editor locked and takes its result; then the editor unlocks.
    func testCancelAfterStopKeepsThePendingNote() async throws {
        try await control("config", ["partial": true, "hold_final": true, "final_text": "Alpha phrase, beta tail."])
        let store = noteApp(streamText: true, layout: false)
        try await recordNote()
        try await until("transcribing") { self.app.state == .transcribing }
        let id = try XCTUnwrap(store.notes.first?.id)
        Signal.cancel.post()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(app.state, .transcribing, "Cancel is for a recording")
        XCTAssertTrue(editorLocked(id), "the editor stays locked")
        try await control("release_final")
        try await until("the note takes its result") { self.app.state == .idle && store.notes.first?.text == "Alpha phrase, beta tail." }
        XCTAssertFalse(editorLocked(id))
    }

    /// Review of b47a9ae, 4: a quiet result that arrives more than 5 minutes after the mic tap
    /// (a long recording) is still typed: the limit counts from the app's last state change.
    func testAResultAfterFiveMinutesIsStillTyped() async throws {
        try await control("config", ["partial": true, "hold_final": true])
        let (keyboard, field) = try await quietKeyboard()
        keyboard.model.stopDictation()
        try await until("transcribing") { self.app.state == .transcribing }
        // The mic was tapped 6 minutes ago (the recording took that long).
        Shared.defaults.set(Date().timeIntervalSince1970 - 360, forKey: Shared.Key.requestedAt)
        Shared.commit()
        try await control("release_final")
        try await until("the result is typed") { keyboard.model.refresh(); return field.text == "Alpha phrase. Beta tail." }
    }

    /// 5. A recording asked for while a note waits for its result does not start: the note keeps
    /// its editor locked and takes its own result, and the editor unlocks once the result is in.
    /// Then the keyboard can record.
    func testNoRecordingStartsWhileANoteWaitsForItsResult() async throws {
        try await control("config", ["partial": true, "hold_final": true, "final_text": "Alpha phrase, beta tail."])
        let store = noteApp(streamText: true, layout: false)
        try await recordNote()
        try await recorded("tail")
        let id = try XCTUnwrap(store.notes.first?.id)
        Shared.defaults.set(Date().timeIntervalSince1970, forKey: Shared.Key.requestedAt)
        Shared.commit()
        app.openedFromKeyboard(host: Shared.appBundleID)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(app.state, .transcribing, "no recording starts")
        XCTAssertTrue(editorLocked(id), "the note's editor stays locked")
        try await control("release_final")
        try await until("the note takes its result") { self.app.state == .idle && store.notes.first?.text == "Alpha phrase, beta tail." }
        XCTAssertFalse(editorLocked(id), "the editor unlocks with the result")
        let (keyboard, _) = keyboard()
        try await first(keyboard)
        XCTAssertNotEqual(app.liveNoteID, id)
        microphone.feed()
        try await stop(keyboard)
    }

    /// 6. The note's stream fails after its tail: no recording starts during the recovery, which
    /// uploads with the note's own layout style and saves the note. The editor unlocks after it.
    func testANotesRecoveryKeepsItsOwnRequest() async throws {
        try await control("config", ["partial": true, "hold_final": true, "final_error": true, "upload_success": true])
        let store = noteApp(streamText: true, layout: true)
        try await recordNote()
        try await recorded("tail")
        let id = try XCTUnwrap(store.notes.first?.id)
        Shared.defaults.set(Date().timeIntervalSince1970, forKey: Shared.Key.requestedAt)
        Shared.commit()
        app.openedFromKeyboard(host: "com.apple.MobileSMS")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(app.state, .transcribing, "no recording starts")
        try await control("release_final")
        try await until("the note takes the uploaded text") { self.app.state == .idle && store.notes.first?.text == "Alpha phrase. Beta tail." }
        let upload = try await records().first { $0["event"] as? String == "upload-options" }
        XCTAssertEqual(upload?["style"] as? String, "note", "the upload is the note's, not the next request's")
        XCTAssertFalse(editorLocked(id))
    }

    /// The note editor opened on the note before the final result: an unedited draft takes the
    /// final text and saves nothing on close; an edited draft keeps its text and saves it.
    func testNoteEditorDraftFollowsTheNoteUntilEdited() {
        var draft = NoteDraft("Alpha phrase.")
        draft.stored("Alpha phrase, beta tail.")
        XCTAssertEqual(draft.text, "Alpha phrase, beta tail.", "an unedited draft takes the result")
        XCTAssertNil(draft.save(), "closing an unedited draft writes nothing over the note")
        draft.type("Alpha phrase, beta tail. More.", live: false)
        draft.stored("Something else.")
        XCTAssertEqual(draft.text, "Alpha phrase, beta tail. More.", "an edit is not replaced under the user")
        XCTAssertEqual(draft.save(), "Alpha phrase, beta tail. More.")
    }

    /// While the note is being recorded or transcribed its live text owns it: the editor is read
    /// only, so typing then is refused and closing saves nothing; the live text still shows. Once
    /// the dictation ends, typing is kept and saved, and a later result no longer replaces it.
    func testNoteEditorDraftDuringTranscription() {
        var draft = NoteDraft("Alpha phrase.")
        draft.type("Alpha phrase. Mine.", live: true)
        XCTAssertEqual(draft.text, "Alpha phrase.", "no typing while the live text owns the note")
        draft.stored("Alpha phrase, beta tail.")
        XCTAssertEqual(draft.text, "Alpha phrase, beta tail.", "the result shows")
        XCTAssertNil(draft.save(), "closing during transcription writes nothing")
        draft.type("Alpha phrase, beta tail. Mine.", live: false)
        draft.stored("Something else.")
        XCTAssertEqual(draft.save(), "Alpha phrase, beta tail. Mine.", "typing after the dictation is kept")
    }
}

private final class SyntheticMicrophone: DictationRecording {
    var onEvent: ((String) -> Void)?
    private let lock = NSLock()
    private var samples: [Int16] = []
    private var sink: (([Int16]) -> Void)?
    private var paused = false
    var running = false
    var starts = 0
    var silentFor: TimeInterval { 0 }
    var level: Float { 0.1 }
    var capturedSeconds: Double { lock.withLock { Double(samples.count) / Recorder.rate } }
    func requestPermission() async -> Bool { true }
    func start() throws { if !running { starts += 1 }; running = true }
    /// As `Recorder.stop()`: the capture's samples are dropped.
    func stop() { lock.withLock { running = false; samples = []; sink = nil } }
    func setPaused(_ on: Bool) { lock.withLock { paused = on } }
    func beginCapture(sink: (([Int16]) -> Void)?) { lock.withLock { samples = []; paused = false; self.sink = sink } }
    func feed() {
        let chunk = (0..<6400).map { Int16(4000 * sin(Double($0) * 2 * .pi * 440 / Recorder.rate)) }
        lock.withLock { if !paused { samples += chunk; sink?(chunk) } }
    }
    /// Holds the next `endCapture` that runs off the main thread (a worker taking the samples)
    /// until it is signalled.
    var holdNextEnd: DispatchSemaphore? {
        get { lock.withLock { heldEnd } }
        set { lock.withLock { heldEnd = newValue } }
    }
    private var heldEnd: DispatchSemaphore?
    func endCapture() -> [Int16] {
        if !Thread.isMainThread {
            let hold: DispatchSemaphore? = lock.withLock { let hold = heldEnd; heldEnd = nil; return hold }
            hold?.wait()
        }
        return lock.withLock {
            let audio = samples
            samples = []
            sink = nil
            return audio
        }
    }
}

@MainActor
private final class TestField: TextTarget {
    var text = ""
    var connected = true
    var insertions = 0
    var dropped = 0
    var documentContextBeforeInput: String? { connected ? text : nil }
    var documentContextAfterInput: String? { connected ? "" : nil }
    var autocorrectionType: UITextAutocorrectionType { .no }
    var autocapitalizationType: UITextAutocapitalizationType { .none }
    var returnKeyType: UIReturnKeyType { .default }
    var keyboardType: UIKeyboardType { .default }
    var hasText: Bool { connected && !text.isEmpty }
    let documentIdentifier: UUID? = UUID()
    func insertText(_ text: String) { if connected { self.text += text; insertions += 1 } else { dropped += 1 } }
    func deleteBackward() { if !text.isEmpty { text.removeLast() } }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
}
