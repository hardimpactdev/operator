import Foundation
import Testing
@testable import OperatorCore

// Routing, status codes, bodies and deadlines (control.rs `handle_request`, React's
// `dictation-control` listener) without a socket.
@Suite struct ControlServiceTests {
    func authorized(_ method: String, _ path: String, _ headers: [(String, String)] = [], body: String = "") -> HTTPRequest {
        controlRequest(method, path, [("Authorization", "Bearer " + String(repeating: "a", count: 64))] + headers, body: body)
    }

    @Test func the_host_must_be_local_with_the_port() async {
        let (service, _) = controlService()
        for host in ["example.com:12321", "127.0.0.1:12322", "127.0.0.1"] {
            var request = authorized("GET", "/status")
            request.headers[0] = HTTPHeader("Host", host)
            let response = await service.respond(to: request)
            #expect(response.status == 403)
            #expect(response.json?["error"] == "Use localhost or 127.0.0.1 to reach Operator.")
        }
        service.port = 15000
        var moved = authorized("GET", "/status")
        moved.headers[0] = HTTPHeader("Host", "localhost:15000")
        #expect(await service.respond(to: moved).status == 200)
    }

    @Test func status_answers_the_published_snapshot_with_the_live_keyboard() async throws {
        let handler = FakeControlHandler()
        let (service, _) = controlService(handler: handler)
        service.setKeyboardProvider { KeyboardStatus(accessibility: true, inputMonitoring: true, hotkey: true, secureInput: false) }
        let starting = await service.respond(to: authorized("GET", "/status"))
        #expect(starting.status == 200)
        #expect(starting.json?["status"] == "starting")
        #expect(starting.json?["keyboard"]?["hotkey"] == true)
        #expect(starting.header("Content-Type") == "application/json")
        #expect(starting.header("Cache-Control") == "no-store")
        handler.board.publish(try JSONDecoder().decode(StatusSnapshot.self, from: statusFixture("recording")))
        let recording = await service.respond(to: authorized("GET", "/status"))
        #expect(recording.json?["status"] == "recording")
        #expect(recording.json?["keyboard"]?["accessibility"] == true)
        #expect(recording.json?["keyboard"]?["escapeShortcut"]?["registered"] == false)
        #expect(handler.requests.isEmpty)
    }

    @Test func unknown_routes_wrong_methods_and_bodies() async {
        let (service, _) = controlService()
        #expect(await service.respond(to: authorized("GET", "/missing")).status == 404)
        #expect(await service.respond(to: authorized("GET", "/status?x=1")).status == 404)
        #expect(await service.respond(to: authorized("POST", "/status")).status == 404)
        let get = await service.respond(to: authorized("GET", "/dictate"))
        #expect(get.status == 405)
        #expect(get.json?["error"] == "Use POST for recording controls")
        #expect(await service.respond(to: authorized("GET", "/dictate-stop")).status == 405)
        #expect(await service.respond(to: authorized("POST", "/dictate", body: #"{"paste":"false"}"#)).status == 400)
        #expect(await service.respond(to: authorized("POST", "/dictate", body: #"{"unknown":true}"#)).status == 400)
        var large = authorized("POST", "/dictate")
        large.bodyUnread = true
        #expect(await service.respond(to: large).status == 413)
        for header in [("Transfer-Encoding", "chunked"), ("Upgrade", "websocket"), ("Connection", "keep-alive, Upgrade")] {
            let response = await service.respond(to: authorized("POST", "/dictate", [header]))
            #expect(response.status == 413, "\(header)")
            #expect(response.json?["error"]?.stringValue?.hasPrefix("Body must be at most 1024 bytes") == true)
        }
        var binary = authorized("POST", "/dictate")
        binary.body = Data([0xff, 0xfe])
        #expect(await service.respond(to: binary).json?["error"] == "Invalid body")
    }

    @Test func dictation_routes_reach_the_coordinator_with_their_options() async throws {
        let handler = FakeControlHandler { request in
            .accepted(request.action.rawValue, .arming)
        }
        let (service, _) = controlService(handler: handler)
        let started = ContinuousClock.now
        let response = await service.respond(to: authorized("POST", "/dictate/start", body: #"{"paste":false}"#))
        #expect(response.status == 202)
        #expect(response.json == ["code": 202, "action": "start", "status": "arming"])
        for path in ["/dictate", "/dictate/stop", "/dictate-stop", "/dictate/cancel"] {
            _ = await service.respond(to: authorized("POST", path))
        }
        let requests = handler.requests
        #expect(requests.map(\.action) == [.start, .toggle, .stop, .stopAndWait, .cancel])
        #expect(requests.map(\.id) == ["0", "1", "2", "3", "4"])
        #expect(requests[0].paste == false)
        #expect(requests[1].paste == nil)
        #expect(requests[0].expires - started >= .seconds(3) && requests[0].expires - started < .milliseconds(3500))
        #expect(!requests[0].isExpired)
    }

    @Test func session_requests_carry_the_session_and_its_stop_waits() async {
        let handler = FakeControlHandler { request in
            request.action == .stop ? ControlReply(code: 200, ["status": "complete", "session": .string(request.session ?? ""), "text": "Hi"])
                                    : .accepted(request.action.rawValue, .arming)
        }
        let (service, _) = controlService(handler: handler)
        let start = await service.respond(to: authorized("POST", "/dictate/start", body: #"{"session":"s1"}"#))
        #expect(start.status == 202)
        let stop = await service.respond(to: authorized("POST", "/dictate/stop", body: #"{"session":"s1"}"#))
        #expect(stop.json == ["code": 200, "status": "complete", "session": "s1", "text": "Hi"])
        #expect(handler.requests.map(\.session) == ["s1", "s1"])
        #expect(handler.requests[1].waits && !handler.requests[0].waits)
        _ = await service.respond(to: authorized("POST", "/dictate/wait", body: #"{"session":"s1"}"#))
        #expect(handler.requests.last?.action == .wait && handler.requests.last?.waits == true)
        #expect(await service.respond(to: authorized("POST", "/dictate/wait")).status == 400)
        #expect(await service.respond(to: authorized("POST", "/dictate", body: #"{"session":"s1"}"#)).status == 400)
        #expect(await service.respond(to: authorized("POST", "/dictate/start", body: #"{"session":"s 1"}"#)).status == 400)
        #expect(handler.requests.count == 3)

        let slow = FakeControlHandler { _ in
            try? await Task.sleep(for: .seconds(5))
            return .pasted
        }
        let (late, _) = controlService(handler: slow)
        late.setDeadline { $0.waits ? .milliseconds(80) : .milliseconds(40) }
        #expect(await late.respond(to: authorized("POST", "/dictate/stop", body: #"{"session":"s1"}"#)).status == 504)
        #expect(await late.respond(to: authorized("POST", "/dictate/stop")).status == 503)
    }

    @Test func the_coordinator_reply_sets_the_status_code() async {
        for reply in [ControlReply.unchanged(.recording), .accepted("stop", .transcribing), .busy(.transcribing), .pasted,
                      .noActiveDictation, .commandExecuting, .noSpeech, .failed("Speech worker stopped"), .completionTimedOut,
                      .pasteSkipped(nil), .cancelled(), .expired] {
            let (service, _) = controlService(handler: FakeControlHandler { _ in reply })
            let response = await service.respond(to: authorized("POST", "/dictate-stop"))
            #expect(response.status == reply.code)
            #expect(response.json == reply.body)
            #expect(response.json?["code"]?.intValue == Int64(reply.code))
        }
        #expect(ControlReply.pasted.body == ["code": 200, "status": "complete", "transcribed": true, "pasted": true])
        #expect(ControlReply.noSpeech.code == 422)
        #expect(ControlReply.completionTimedOut.code == 504)
    }

    @Test func a_late_coordinator_gets_503_and_a_late_completion_504() async {
        let handler = FakeControlHandler { _ in
            try? await Task.sleep(for: .seconds(5))
            return .pasted
        }
        let (service, _) = controlService(handler: handler)
        service.setDeadline { _ in .milliseconds(50) }
        let start = await service.respond(to: controlRequest("POST", "/dictate/start", [("X-Operator-Token", service.token), ("Origin", "https://example.com")]))
        #expect(start.status == 503)
        #expect(start.json == ["error": "Operator did not finish the request in time. Check /status before retrying."])
        #expect(start.header("Access-Control-Allow-Origin") == "https://example.com")
        #expect(await service.respond(to: authorized("POST", "/dictate-stop")).status == 504)
    }

    @Test func without_a_coordinator_requests_time_out_at_once() async {
        let (service, _) = controlService()
        service.setHandler(nil)
        #expect(await service.respond(to: authorized("POST", "/dictate")).status == 503)
        #expect(await service.respond(to: authorized("POST", "/dictate-stop")).status == 504)
    }

    @Test func turning_the_api_off_answers_waiting_requests_with_503() async throws {
        let (service, prompt) = controlService(handler: FakeControlHandler { _ in
            try? await Task.sleep(for: .seconds(5))
            return .pasted
        })
        let waiting = Task { await service.respond(to: authorized("POST", "/dictate-stop")) }
        try await Task.sleep(for: .milliseconds(100))
        service.cancelPending()
        let response = await waiting.value
        #expect(response.status == 503)
        #expect(response.json == ["code": 503, "error": "Local API disabled"])
        #expect(prompt.cancelled == 1)
    }

    @Test func the_deadlines() {
        #expect(ControlTimeouts.acknowledgement == .seconds(3))
        #expect(ControlTimeouts.completion == .seconds(119))
        #expect(ControlTimeouts.serverCompletion == .seconds(120))
        #expect(ControlTimeouts.approval == .seconds(60))
        #expect(ControlTimeouts.server(for: .stopAndWait) == .seconds(120))
        #expect(ControlTimeouts.server(for: .wait) == .seconds(120))
        #expect(ControlTimeouts.server(for: DictationRequest(id: "1", action: .stop, paste: nil, session: "a", expires: .now)) == .seconds(120))
        #expect(ControlTimeouts.server(for: DictationRequest(id: "1", action: .start, paste: nil, session: "a", expires: .now)) == .seconds(3))
        for action in [DictationAction.toggle, .start, .stop, .cancel] { #expect(ControlTimeouts.server(for: action) == .seconds(3)) }
        #expect(OriginGate().timeout == .seconds(60))
    }

    @Test func expired_requests() {
        let past = DictationRequest(id: "1", action: .start, paste: nil, expires: .now - .milliseconds(1))
        #expect(past.isExpired)
        #expect(ControlReply.expired.body == ["code": 503, "error": "Request expired before Operator could handle it"])
    }
}

@Suite struct HTTPParserTests {
    func parse(_ text: String) -> HTTPParseResult { HTTPRequestParser.parse(Data(text.utf8)) }

    @Test func a_request_with_a_small_body() {
        guard case .complete(let request) = parse("POST /dictate HTTP/1.1\r\nHost: 127.0.0.1:12321\r\nx-operator-token:  abc \r\nContent-Length: 15\r\n\r\n{\"paste\":false}") else {
            Issue.record("not parsed"); return
        }
        #expect(request.method == "POST")
        #expect(request.target == "/dictate")
        #expect(request.header("X-Operator-Token") == "abc")
        #expect(String(decoding: request.body, as: UTF8.self) == #"{"paste":false}"#)
        #expect(!request.bodyUnread)
    }

    @Test func partial_requests_wait_for_more() {
        #expect(parse("GET /status HTTP/1.1\r\nHost: x") == .incomplete)
        #expect(parse("POST /dictate HTTP/1.1\r\nContent-Length: 10\r\n\r\n{}") == .incomplete)
    }

    @Test func large_and_streamed_bodies_are_not_read() {
        guard case .complete(let large) = parse("POST /dictate HTTP/1.1\r\nContent-Length: 1025\r\n\r\n") else { Issue.record("large"); return }
        #expect(large.bodyUnread)
        guard case .complete(let chunked) = parse("POST /dictate HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n") else { Issue.record("chunked"); return }
        #expect(chunked.bodyUnread)
        guard case .complete(let limit) = parse("POST /dictate HTTP/1.1\r\nContent-Length: 1024\r\n\r\n" + String(repeating: " ", count: 1024)) else { Issue.record("limit"); return }
        #expect(!limit.bodyUnread && limit.body.count == 1024)
    }

    @Test func malformed_requests_are_refused() {
        for text in ["GARBAGE\r\n\r\n", "GET /status\r\n\r\n", "GET status HTTP/1.1\r\n\r\n", "GET /status HTTP/1.1\r\nNoColon\r\n\r\n",
                     "POST /dictate HTTP/1.1\r\nContent-Length: x\r\n\r\n"] {
            guard case .invalid(let response) = parse(text) else { Issue.record("\(text) parsed"); continue }
            #expect(response.status == 400)
        }
        guard case .invalid(let version) = parse("GET /status HTTP/2.0\r\n\r\n") else { Issue.record("version"); return }
        #expect(version.status == 505)
        guard case .invalid(let huge) = parse("GET /status HTTP/1.1\r\nX: " + String(repeating: "a", count: HTTPLimits.head + 10)) else { Issue.record("huge"); return }
        #expect(huge.status == 431)
    }

    @Test func responses_close_the_connection() {
        let response = ControlResponses.json(200, ["ok": true], cors: "http://tool.test")
        let text = String(decoding: response.serialized(), as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(text.contains("Content-Length: 11\r\n"))
        #expect(text.contains("Connection: close\r\n"))
        #expect(text.hasSuffix("\r\n\r\n{\"ok\":true}"))
        let empty = String(decoding: ControlResponses.json(204, .null, cors: "http://tool.test").serialized(), as: UTF8.self)
        #expect(empty.hasSuffix("Connection: close\r\n\r\n"))
        #expect(!empty.contains("Content-Length"))
    }
}
