import Foundation
import Synchronization
import Testing
@testable import OperatorCore

/// A coordinator that answers every dictation route with `reply` and serves `board`.
final class FakeControlHandler: ControlHandler {
    let board = StatusBoard()
    private let reply: @Sendable (DictationRequest) async -> ControlReply
    private let received = Mutex<[DictationRequest]>([])
    init(_ reply: @escaping @Sendable (DictationRequest) async -> ControlReply = { _ in ControlReply(code: 200, ["ok": true]) }) {
        self.reply = reply
    }
    func handleDictation(_ request: DictationRequest) async -> ControlReply {
        received.withLock { $0.append(request) }
        return await reply(request)
    }
    func statusSnapshot() -> StatusSnapshot? { board.current }
    var requests: [DictationRequest] { received.withLock { $0 } }
}

/// The Local API with a fake coordinator, the token `a…a`, and a prompt that answers after 100 ms.
func controlService(_ answer: ApprovalAnswer = .deny, timeout: Duration = .seconds(5), handler: FakeControlHandler = FakeControlHandler()) -> (ControlService, FakeApprovalPrompt) {
    let prompt = FakeApprovalPrompt(answer, delay: .milliseconds(100))
    let service = ControlService(gate: OriginGate(prompter: prompt))
    service.gate.timeout = timeout
    service.token = String(repeating: "a", count: 64)
    service.setHandler(handler)
    return (service, prompt)
}

// Port of the tests in src-tauri/src/control.rs, by name. Rust's server tests ran a real
// tiny_http server; these call `ControlService` directly (ControlServerTests covers the socket).
@Suite struct ControlTests {
    let preflight = [("Origin", "http://tool.test:8000"), ("Access-Control-Request-Method", "POST"), ("Access-Control-Request-Headers", "content-type"), ("Access-Control-Request-Private-Network", "true")]

    @Test func cancel_is_a_route() {
        // Annotator cancels its comment panel's dictation with it.
        #expect(ControlRoutes.action("/dictate/cancel", "POST") == "cancel dictation")
        #expect(ControlRoutes.action("/dictate/cancel", "GET") == nil)
        #expect(ControlRoutes.dictation("/dictate/cancel") == .cancel)
    }

    @Test func every_route_and_its_prompt_action() {
        #expect(ControlRoutes.action("/status", "GET") == "read the dictation status")
        #expect(ControlRoutes.action("/dictate", "POST") == "start or stop dictation")
        #expect(ControlRoutes.action("/dictate/start", "POST") == "start dictation")
        #expect(ControlRoutes.action("/dictate/stop", "POST") == "stop dictation")
        #expect(ControlRoutes.action("/dictate-stop", "POST") == "stop dictation and paste the text")
        #expect(ControlRoutes.action("/status", "POST") == nil)
        #expect(ControlRoutes.action("/status?x=1", "GET") == nil)
        #expect(ControlRoutes.dictation("/dictate") == .toggle)
        #expect(ControlRoutes.dictation("/dictate-stop") == .stopAndWait)
        #expect(ControlRoutes.action("/dictate/wait", "POST") == "wait for a dictation's text")
        #expect(ControlRoutes.dictation("/dictate/wait") == .wait)
        #expect(ControlRoutes.dictation("/status") == nil)
    }

    func browserRequest(_ origin: String) -> HTTPRequest {
        controlRequest("OPTIONS", "/dictate", [("Origin", origin), ("Sec-Fetch-Site", "cross-site"), ("Access-Control-Request-Method", "POST"), ("Access-Control-Request-Headers", "content-type")])
    }

    @Test func preflights_need_their_shape_and_a_local_host() {
        let port = ControlConfig.defaultPort
        for origin in ["null", "https://example.com", "https://annotate.example.test", "http://localhost:3000"] {
            let request = browserRequest(origin)
            #expect(ControlRoutes.trustedHost(request, port: port))
            #expect(ControlRoutes.validPreflight(request))
        }
        for host in ["example.com:\(port)", "127.0.0.1:1", "127.0.0.1:\(port).evil", "evil127.0.0.1:\(port)", "127.0.0.1"] {
            #expect(!ControlRoutes.trustedHost(HTTPRequest(method: "GET", target: "/", headers: [HTTPHeader("Host", host)]), port: port), "\(host)")
        }
        #expect(ControlRoutes.trustedHost(HTTPRequest(method: "GET", target: "/", headers: [HTTPHeader("Host", "localhost:\(port)")]), port: port))
        #expect(!ControlRoutes.trustedHost(HTTPRequest(method: "GET", target: "/"), port: port))
    }

    @Test func requests_need_the_token() {
        let token = ControlConfig.newToken()
        #expect(ControlConfig.validToken(token))
        #expect(token != ControlConfig.newToken())
        func authorized(_ headers: [(String, String)], _ token: String) -> Bool {
            ControlRoutes.authorized(controlRequest("GET", "/status", headers), token: token)
        }
        #expect(authorized([("Authorization", "Bearer \(token)")], token))
        #expect(authorized([("Authorization", "bearer \(token)")], token))
        #expect(authorized([("X-Operator-Token", token)], token))
        let wrong = "Bearer \(ControlConfig.newToken())"
        let short = "Bearer \(token.prefix(63))"
        for headers in [[], [("Authorization", wrong)], [("Authorization", short)], [("Authorization", "Basic \(token)")], [("Authorization", token)], [("X-Operator-Token", "")]] {
            #expect(!authorized(headers, token), "\(headers)")
        }
        // No token (it could not be created): nothing gets in, not even an empty header.
        #expect(!authorized([("X-Operator-Token", "")], ""))
        #expect(!authorized([("Authorization", "Bearer ")], ""))
    }

    @Test func preflight_allows_the_token_headers() {
        let preflight = controlRequest("OPTIONS", "/dictate", [("Origin", "https://example.com"), ("Access-Control-Request-Method", "POST"), ("Access-Control-Request-Headers", "content-type, authorization, x-operator-token")])
        #expect(ControlRoutes.validPreflight(preflight))
        let other = HTTPRequest(method: "OPTIONS", target: "/dictate", headers: [HTTPHeader("Origin", "https://example.com"), HTTPHeader("Access-Control-Request-Method", "POST"), HTTPHeader("Access-Control-Request-Headers", "x-other")])
        #expect(!ControlRoutes.validPreflight(other))
    }

    @Test func concurrent_config_saves_are_atomic_and_private() throws {
        let dir = controlTemporaryDirectory("concurrent-control")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "control.json")
        let errors = Mutex<[String]>([])
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            do {
                try ControlConfig(enabled: index.isMultiple(of: 2), token: String(repeating: "a", count: 64),
                                  allowedOrigins: ["https://writer\(index).test"]).save(to: url)
            } catch { errors.withLock { $0.append(error.localizedDescription) } }
        }
        #expect(errors.withLock { $0.isEmpty })
        #expect(ControlConfig.load(from: url).allowedOrigins.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["control.json"])
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode.map { $0 & 0o777 } == 0o600)
    }

    @Test func config_keeps_the_token_private_and_old_files_working() throws {
        let dir = controlTemporaryDirectory("control")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "control.json")
        #expect(ControlConfig.load(from: url) == ControlConfig())
        #expect(ControlConfig().askOrigins)
        // An install from before tokens: enabled, no token.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"enabled":true}"#.utf8).write(to: url)
        #expect(ControlConfig.load(from: url) == ControlConfig(enabled: true))
        // An install from before the website list.
        let token = ControlConfig.newToken()
        try Data(#"{"enabled":true,"token":"\#(token)"}"#.utf8).write(to: url)
        #expect(ControlConfig.load(from: url) == ControlConfig(enabled: true, token: token))
        let saved = ControlConfig(enabled: true, token: token, allowedOrigins: ["http://tool.test:8000", "*.abc.test"], askOrigins: false)
        try saved.save(to: url)
        #expect(ControlConfig.load(from: url) == saved)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode.map { $0 & 0o777 } == 0o600)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "control.tmp").path))
        var off = saved
        off.enabled = false
        try off.save(to: url)
        #expect(ControlConfig.load(from: url).enabled == false)
        // A chosen port survives; ports below 1024 and nonsense mean the default.
        try ControlConfig(enabled: false, port: 15000, token: token).save(to: url)
        #expect(ControlConfig.load(from: url).port == 15000)
        for bad in [#""port":80"#, #""port":70000"#, #""port":"x""#] {
            try Data(#"{"enabled":true,\#(bad)}"#.utf8).write(to: url)
            #expect(ControlConfig.load(from: url).port == nil, "\(bad)")
        }
        try Data(#"{"enabled":true,"token":"short"}"#.utf8).write(to: url)
        #expect(ControlConfig.load(from: url).token == nil)
    }

    @Test func config_is_written_as_tauri_wrote_it() {
        let token = String(repeating: "b", count: 64)
        #expect(ControlConfig(enabled: true, token: token, allowedOrigins: ["*.test", "http://a.test:8000"], askOrigins: true).text() == """
        {
          "enabled": true,
          "token": "\(token)",
          "allowedOrigins": [
            "*.test",
            "http://a.test:8000"
          ],
          "askOrigins": true
        }
        """)
        #expect(ControlConfig(enabled: nil, port: 15000).text() == """
        {
          "enabled": false,
          "token": null,
          "allowedOrigins": [],
          "askOrigins": true,
          "port": 15000
        }
        """)
    }

    @Test func an_approved_preflight_reflects_the_origin_and_the_request_follows_without_a_prompt() async throws {
        let (service, prompt) = controlService(.allow)
        let response = await service.respond(to: controlRequest("OPTIONS", "/dictate", preflight))
        #expect(response.status == 204)
        #expect(response.body.isEmpty)
        #expect(response.header("Access-Control-Allow-Origin") == "http://tool.test:8000")
        #expect(response.header("Access-Control-Allow-Private-Network") == "true")
        #expect(response.header("Access-Control-Allow-Methods") == "GET, POST, OPTIONS")
        #expect(response.header("Access-Control-Allow-Headers")?.contains("X-Operator-Token") == true)
        #expect(response.header("Vary")?.hasPrefix("Origin") == true)
        let post = await service.respond(to: controlRequest("POST", "/dictate", [("Origin", "http://tool.test:8000")]))
        #expect(post.status == 200)
        #expect(post.header("Access-Control-Allow-Origin") == "http://tool.test:8000")
        #expect(prompt.count == 1)
        #expect(service.gate.settings().allowed == ["http://tool.test:8000"])
        // Another port of the same host is another origin: it asks again.
        _ = await service.respond(to: controlRequest("GET", "/status", [("Origin", "http://tool.test:8001")]))
        #expect(prompt.count == 2)
    }

    @Test func a_pattern_lets_every_matching_origin_in_without_a_prompt() async throws {
        let (service, prompt) = controlService(.deny)
        _ = try service.gate.add("*.test")
        for origin in ["http://tool.test:8000", "https://a.b.other.test", "http://x.test"] {
            let response = await service.respond(to: controlRequest("GET", "/status", [("Origin", origin)]))
            #expect(response.status == 200)
            #expect(response.header("Access-Control-Allow-Origin") == origin)
        }
        #expect(prompt.count == 0)
    }

    @Test func a_denied_website_gets_a_readable_403_and_no_second_prompt() async {
        let (service, prompt) = controlService(.deny)
        let response = await service.respond(to: controlRequest("OPTIONS", "/dictate", preflight))
        #expect(response.status == 403)
        #expect(response.header("Access-Control-Allow-Origin") == "http://tool.test:8000")
        #expect(response.json?["error"] == "origin_denied")
        #expect(response.json?["origin"] == "http://tool.test:8000")
        #expect(response.json?["message"]?.stringValue?.contains("Settings → Local API") == true)
        let post = await service.respond(to: controlRequest("POST", "/dictate", [("Origin", "http://tool.test:8000")]))
        #expect(post.status == 403)
        #expect(post.json?["error"] == "origin_denied")
        #expect(prompt.count == 1)
    }

    @Test func concurrent_requests_join_one_prompt() async {
        let (service, prompt) = controlService(.allow)
        let statuses = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<4 { group.addTask { await service.respond(to: controlRequest("POST", "/dictate/start", [("Origin", "http://tool.test:8000")])).status } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(statuses == [200, 200, 200, 200])
        #expect(prompt.count == 1)
    }

    @Test func an_unanswered_prompt_times_out_with_403() async {
        let (service, _) = controlService(.allow, timeout: .milliseconds(50))
        let start = ContinuousClock.now
        let response = await service.respond(to: controlRequest("POST", "/dictate", [("Origin", "http://tool.test:8000")]))
        #expect(ContinuousClock.now - start >= .milliseconds(50))
        #expect(response.status == 403)
        #expect(response.header("Access-Control-Allow-Origin") == "http://tool.test:8000")
        #expect(response.json?["error"] == "approval_timed_out")
        #expect(service.gate.settings().allowed.isEmpty)
    }

    @Test func null_origins_and_unknown_routes_never_prompt() async {
        let (service, prompt) = controlService(.allow)
        let null = await service.respond(to: controlRequest("POST", "/dictate", [("Origin", "null")]))
        #expect(null.status == 403)
        #expect(null.header("Access-Control-Allow-Origin") == nil)
        #expect(null.json?["error"] == "origin_not_allowed")
        #expect(await service.respond(to: controlRequest("POST", "/missing", [("Origin", "http://tool.test")])).status == 403)
        #expect(await service.respond(to: controlRequest("GET", "/dictate", [("Origin", "http://tool.test")])).status == 403)
        #expect(await service.respond(to: controlRequest("OPTIONS", "/missing", preflight)).status == 404)
        #expect(await service.respond(to: controlRequest("OPTIONS", "/dictate", [("Origin", "http://tool.test"), ("Access-Control-Request-Method", "DELETE")])).status == 403)
        #expect(prompt.count == 0)
    }

    @Test func scripts_need_the_token_and_a_token_admits_any_origin() async {
        let (service, prompt) = controlService(.deny)
        let token = service.token
        let missing = await service.respond(to: controlRequest("GET", "/status"))
        #expect(missing.status == 401)
        #expect(missing.header("Access-Control-Allow-Origin") == nil)
        #expect(missing.json?["error"]?.stringValue?.hasPrefix("Send the Local API token") == true)
        let bearer = await service.respond(to: controlRequest("GET", "/status", [("Authorization", "Bearer \(token)")]))
        #expect(bearer.status == 200)
        #expect(bearer.header("Access-Control-Allow-Origin") == nil)
        let browser = await service.respond(to: controlRequest("POST", "/dictate", [("Origin", "https://example.com"), ("X-Operator-Token", token)]))
        #expect(browser.status == 200)
        #expect(browser.header("Access-Control-Allow-Origin") == "https://example.com")
        #expect(prompt.count == 0)
        #expect(service.gate.overview().activity[0].outcome == .token)
    }

    @Test func recording_options_are_strict() {
        typealias Options = ControlRoutes.Options
        #expect(ControlRoutes.parseOptions("") == .success(Options()))
        #expect(ControlRoutes.parseOptions("  \n") == .success(Options()))
        #expect(ControlRoutes.parseOptions(#"{"paste":false}"#) == .success(Options(paste: false)))
        #expect(ControlRoutes.parseOptions(#"{"paste":null}"#) == .success(Options()))
        #expect(ControlRoutes.parseOptions("{}") == .success(Options()))
        #expect(ControlRoutes.parseOptions(#"{"paste":"false"}"#) == .failure(.invalid))
        #expect(ControlRoutes.parseOptions(#"{"paste":1}"#) == .failure(.invalid))
        #expect(ControlRoutes.parseOptions(#"{"unexpected":true}"#) == .failure(.invalid))
        #expect(ControlRoutes.parseOptions("null") == .failure(.invalid))
        #expect(ControlRoutes.parseOptions("[]") == .failure(.invalid))
    }

    @Test func session_options_are_strict() {
        typealias Options = ControlRoutes.Options
        let long = String(repeating: "a", count: 200)
        for action in [DictationAction.start, .stop, .cancel, .wait] {
            #expect(ControlRoutes.parseOptions(#"{"session":"conn_1-A"}"#, for: action) == .success(Options(session: "conn_1-A")))
            #expect(ControlRoutes.parseOptions(#"{"session":"a","paste":false}"#, for: action) == .success(Options(paste: false, session: "a")))
            #expect(ControlRoutes.parseOptions(#"{"session":"\#(long)"}"#, for: action) == .success(Options(session: long)))
        }
        for body in [#"{"session":""}"#, #"{"session":"\#(long)b"}"#, #"{"session":"a b"}"#, #"{"session":"a.b"}"#, #"{"session":"é"}"#,
                     #"{"session":1}"#, #"{"session":true}"#, #"{"session":"a","paste":true}"#, #"{"session":"a","other":1}"#] {
            #expect(ControlRoutes.parseOptions(body, for: .start) == .failure(.invalid), "\(body)")
        }
        // Toggle and /dictate-stop paste; they take no session.
        #expect(ControlRoutes.parseOptions(#"{"session":"a"}"#, for: .toggle) == .failure(.invalid))
        #expect(ControlRoutes.parseOptions(#"{"session":"a"}"#, for: .stopAndWait) == .failure(.invalid))
        // A wait is only for a session.
        for body in ["", "{}", #"{"paste":false}"#] {
            #expect(ControlRoutes.parseOptions(body, for: .wait) == .failure(.invalid), "\(body)")
        }
    }
}
