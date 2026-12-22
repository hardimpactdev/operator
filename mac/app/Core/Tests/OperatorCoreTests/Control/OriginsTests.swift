import Foundation
import Testing
@testable import OperatorCore

// Port of the tests in src-tauri/src/origins.rs, by name.
@Suite struct OriginsTests {
    func origin(_ text: String) -> WebOrigin { WebOrigin(text)! }
    func allows(_ entry: String, _ origin: String) -> Bool { try! OriginEntry.parse(entry).get().matches(self.origin(origin)) }

    @Test func origins_parse_like_browsers_send_them() {
        #expect(origin("http://MyApp.test:8000").description == "http://myapp.test:8000")
        #expect(origin("https://myapp.test:443").description == "https://myapp.test")
        #expect(origin("http://myapp.test").port == 80)
        #expect(origin("http://[::1]:3000").host == "[::1]")
        #expect(origin("http://127.0.0.1:5173").port == 5173)
        for bad in ["null", "", "file://", "chrome-extension://abcdef", "http://a.test/path", "http://a.test:0", "http://a.test:99999",
                    "http://user@a.test", "http://*.test", "ftp://a.test", "http://", "http://a..test"] {
            #expect(WebOrigin(bad) == nil, "\(bad)")
        }
    }

    @Test func exact_origins_match_scheme_host_and_port() {
        #expect(allows("http://myapp.test:8000", "http://myapp.test:8000"))
        #expect(!allows("http://myapp.test:8000", "http://myapp.test:8001"))
        #expect(!allows("http://myapp.test:8000", "https://myapp.test:8000"))
        #expect(!allows("http://myapp.test:8000", "http://other.test:8000"))
        #expect(!allows("http://myapp.test:8000", "http://x.myapp.test:8000"))
        // No port in an exact origin: the scheme's default, as the browser serializes it.
        #expect(allows("http://myapp.test", "http://myapp.test"))
        #expect(!allows("http://myapp.test", "http://myapp.test:8000"))
        #expect(allows("https://myapp.test/", "https://myapp.test:443"))
        #expect(allows("http://[::1]:3000", "http://[::1]:3000"))
    }

    @Test func hosts_without_a_scheme_take_any_scheme_and_port() {
        #expect(allows("myapp.test", "http://myapp.test:8000"))
        #expect(allows("myapp.test", "https://myapp.test"))
        #expect(!allows("myapp.test", "http://x.myapp.test"))
        #expect(allows("myapp.test:8000", "https://myapp.test:8000"))
        #expect(!allows("myapp.test:8000", "https://myapp.test:8001"))
        #expect(allows("localhost", "http://localhost:5173"))
    }

    @Test func wildcards_match_any_depth_below_but_not_the_domain_itself() {
        #expect(allows("*.test", "http://tool.test"))
        #expect(allows("*.test", "https://a.b.tool.test:8443"))
        #expect(allows("*.abc.test", "http://x.abc.test"))
        #expect(allows("*.abc.test", "http://y.x.abc.test:3000"))
        #expect(!allows("*.abc.test", "http://abc.test"))
        #expect(!allows("*.abc.test", "http://xabc.test"))
        #expect(!allows("*.abc.test", "http://abc.test.evil.com"))
        #expect(!allows("*.test", "http://test"))
        #expect(!allows("*.test", "http://tool.testing"))
        // Scheme and port narrow a pattern.
        #expect(allows("https://*.test", "https://tool.test:8443"))
        #expect(!allows("https://*.test", "http://tool.test"))
        #expect(allows("*.test:8000", "http://tool.test:8000"))
        #expect(!allows("*.test:8000", "http://tool.test:8001"))
        #expect(!allows("http://*.test:8000", "https://tool.test:8000"))
        #expect(allows("*.example.com", "https://app.example.com"))
        #expect(allows("*.localhost", "http://tool.localhost:3000"))
        #expect(allows("*.home.arpa", "http://nas.home.arpa"))
    }

    @Test func unsafe_patterns_are_refused_with_a_reason() {
        for (text, reason) in [
            ("*", "every website"), ("http://*", "every website"), ("*.0.1", "IP addresses"), ("foo.*.test", "leading"),
            ("*foo.test", "leading"), ("*.*.test", "leading"), ("null", "never allowed"), ("", "Enter a website"),
            ("ftp://a.test", "http and https"), ("chrome-extension://abc", "http and https"), ("http://a.test/path", "without a path"),
            ("a.test:http", "port"), ("a.test:70000", "port"), ("bad host.test", "valid host"),
        ] {
            guard case .failure(let error) = OriginEntry.parse(text) else { Issue.record("\(text) parsed"); continue }
            #expect(error.message.contains(reason), "\(text): \(error)")
        }
        for text in ["*.test", "*.corp", "*.com", "*.nl", "https://*.dev", "*.co.uk", "*.github.io", "*.arpa", "*.localhost", "*.local",
                     "*.internal", "*.lan", "*.home.arpa", "*.abc.test", "*.example.com", "*.example.co.uk", "*.abc.github.io"] {
            #expect((try? OriginEntry.parse(text).get()) != nil, "\(text)")
        }
    }

    @Test func entries_are_stored_in_one_canonical_form() throws {
        for (text, canonical) in [
            ("HTTP://MyApp.Test:8000/", "http://myapp.test:8000"), ("https://myapp.test:443", "https://myapp.test"),
            ("http://myapp.test", "http://myapp.test"), (" *.Test ", "*.test"), ("https://*.test:8443", "https://*.test:8443"),
            ("myapp.test:80", "myapp.test:80"),
        ] {
            #expect(try OriginEntry.parse(text).get().description == canonical)
            #expect(try OriginEntry.parse(canonical).get() == OriginEntry.parse(text).get())
        }
        #expect(try OriginEntry.parse("http://myapp.test:8000").get().detail == "This website only")
        #expect(try OriginEntry.parse("*.test").get().detail == "Every site under .test · http and https · any port")
        #expect(try OriginEntry.parse("abc.test:8000").get().detail == "Only this host · http and https · port 8000")
        #expect(try OriginEntry.parse("https://*.abc.test").get().detail == "Sites under .abc.test, not abc.test itself · https only · any port")
    }

    @Test func the_site_is_the_domain_above_the_suffix() {
        #expect(Origins.site("foo.abc.test") == "abc.test")
        #expect(Origins.site("abc.test") == "abc.test")
        #expect(Origins.site("a.b.example.com") == "example.com")
        #expect(Origins.site("shop.example.co.uk") == "example.co.uk")
        #expect(Origins.site("me.github.io") == "me.github.io")
        #expect(Origins.site("nas.home.arpa") == "nas.home.arpa")
        for none in ["localhost", "test", "127.0.0.1", "[::1]", "co.uk", "github.io", "home.arpa"] {
            #expect(Origins.site(none) == nil, "\(none)")
        }
    }

    @Test func allowing_lets_held_and_joining_requests_through_with_one_prompt() async {
        let (gate, prompt, saved) = controlGate(.allow, delay: .milliseconds(150))
        let results = await withTaskGroup(of: Result<String, OriginRefusal>.self) { group in
            for _ in 0..<3 { group.addTask { await gate.admit("http://tool.test:8000", action: "start dictation") } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(results == Array(repeating: .success("http://tool.test:8000"), count: 3))
        #expect(prompt.count == 1)
        #expect(prompt.asks[0].action == "start dictation")
        #expect(prompt.asks[0].site == "tool.test")
        #expect(saved.count == 1)
        #expect(gate.settings().allowed == ["http://tool.test:8000"])
        // Now on the list: no new prompt.
        #expect(await gate.admit("http://tool.test:8000", action: "read the status") == .success("http://tool.test:8000"))
        #expect(prompt.count == 1)
        let activity = gate.overview().activity[0]
        #expect(activity.outcome == .allowed)
        #expect(activity.count == 4)
    }

    @Test func allowing_the_site_adds_the_domain_and_its_subdomains() async {
        let (gate, prompt, _) = controlGate(.allowSite("abc.test"))
        #expect(await gate.admit("http://foo.abc.test:8000", action: "start dictation") == .success("http://foo.abc.test:8000"))
        #expect(prompt.asks[0].site == "abc.test")
        #expect(gate.settings().allowed == ["abc.test", "*.abc.test"])
        for other in ["https://abc.test", "http://bar.abc.test:3000", "http://x.y.abc.test"] {
            #expect((try? await gate.admit(other, action: "start dictation").get()) != nil, "\(other)")
        }
        #expect(prompt.count == 1)
        // Other sites still ask.
        #expect((try? await gate.admit("http://other.test", action: "start dictation").get()) != nil)
        #expect(prompt.count == 2)
    }

    @Test func hosts_without_a_site_offer_no_site_button() async {
        let (gate, prompt, _) = controlGate(.allow)
        for origin in ["http://localhost:8000", "http://127.0.0.1:5173", "http://[::1]:3000"] {
            #expect((try? await gate.admit(origin, action: "start dictation").get()) != nil)
        }
        #expect(prompt.asks.allSatisfy { $0.site == nil })
    }

    @Test func denying_is_remembered_for_the_session_including_the_site() async throws {
        let (gate, prompt, saved) = controlGate(.deny, delay: .milliseconds(50))
        #expect(await gate.admit("http://tool.abc.test", action: "start dictation") == .failure(.denied))
        #expect(await gate.admit("http://tool.abc.test", action: "start dictation") == .failure(.denied))
        #expect(await gate.admit("http://other.abc.test:9000", action: "start dictation") == .failure(.denied))
        #expect(prompt.count == 1)
        #expect(saved.count == 0)
        #expect(gate.overview().activity[1].outcome == .denied)
        // Allowing it in Settings wins over the denial.
        _ = try gate.add("tool.abc.test")
        #expect((try? await gate.admit("http://tool.abc.test", action: "start dictation").get()) != nil)
    }

    @Test func no_answer_times_out_and_asks_again_next_time() async throws {
        let (gate, prompt, _) = controlGate(.allow, delay: .seconds(10))
        gate.timeout = .milliseconds(100)
        let start = ContinuousClock.now
        #expect(await gate.admit("http://tool.test", action: "start dictation") == .failure(.timedOut))
        let elapsed = ContinuousClock.now - start
        #expect(elapsed >= .milliseconds(100) && elapsed < .seconds(2))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await gate.admit("http://tool.test", action: "start dictation") == .failure(.timedOut))
        #expect(prompt.count == 2)
        #expect(gate.settings().allowed.isEmpty)
    }

    @Test func one_prompt_at_a_time() async throws {
        let (gate, _, _) = controlGate(.allow, delay: .milliseconds(200))
        let first = Task { await gate.admit("http://one.test", action: "start dictation") }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await gate.admit("http://two.test", action: "start dictation") == .failure(.busy))
        #expect((try? await first.value.get()) != nil)
        #expect((try? await gate.admit("http://two.test", action: "start dictation").get()) != nil)
    }

    @Test func without_asking_unknown_origins_are_refused_at_once() async throws {
        let (gate, prompt, saved) = controlGate(.allow)
        try gate.setAsk(false)
        #expect(saved.count == 1)
        #expect(await gate.admit("http://tool.test", action: "start dictation") == .failure(.notAllowed))
        #expect(prompt.count == 0)
        _ = try gate.add("*.test")
        #expect((try? await gate.admit("http://tool.test", action: "start dictation").get()) != nil)
    }

    @Test func opaque_origins_are_never_allowed_or_asked() async throws {
        let (gate, prompt, _) = controlGate(.allow)
        _ = try gate.add("*.test")
        for header in ["null", "file://", "chrome-extension://abc", "garbage"] {
            #expect(await gate.admit(header, action: "start dictation") == .failure(.notWebsite))
        }
        #expect(prompt.count == 0)
        #expect(gate.overview().activity.isEmpty)
    }

    @Test func settings_add_validate_and_remove() throws {
        let gate = OriginGate()
        #expect(try gate.add("HTTP://MyApp.test:8000/") == "http://myapp.test:8000")
        #expect(throws: ControlError.self) { try gate.add("http://myapp.test:8000") }
        do { _ = try gate.add("http://myapp.test:8000") } catch { #expect(error.message.contains("already")) }
        #expect(throws: ControlError.self) { try gate.add("*") }
        _ = try gate.add("*.test")
        #expect(gate.settings().allowed == ["http://myapp.test:8000", "*.test"])
        try gate.remove("http://myapp.test:8000")
        #expect(gate.settings().allowed == ["*.test"])
        // control.json entries that no longer parse are skipped.
        gate.load(allowed: ["*", "http://a.test"], ask: false)
        #expect(gate.settings().allowed == ["http://a.test"])
        #expect(gate.settings().ask == false)
    }

    @Test func activity_is_capped() async throws {
        let gate = OriginGate()
        _ = try gate.add("*.test")
        for index in 0..<40 { _ = await gate.admit("http://site\(index).test", action: "read the status") }
        let activity = gate.overview().activity
        #expect(activity.count == WebsiteActivityLog.limit)
        #expect(activity[0].origin == "http://site39.test")
    }

    @Test func the_test_hook_answers_allow_site_or_deny() {
        #expect(ApprovalAnswer.testHook("allow", site: "abc.test") == .allow)
        #expect(ApprovalAnswer.testHook("site", site: "abc.test") == .allowSite("abc.test"))
        #expect(ApprovalAnswer.testHook("site", site: nil) == .none)
        #expect(ApprovalAnswer.testHook("deny", site: nil) == .deny)
        #expect(ApprovalAnswer.testHook("yes", site: "abc.test") == .none)
    }

    @Test func refusals_are_readable_json() {
        let body = OriginRefusal.timedOut.body(origin: "http://tool.test", timeout: .seconds(60))
        #expect(body["error"] == "approval_timed_out")
        #expect(body["origin"] == "http://tool.test")
        #expect(body["message"]?.stringValue?.contains("(60 seconds)") == true)
        #expect(OriginRefusal.denied.body(origin: "x", timeout: .seconds(60))["message"]?.stringValue?.contains("Operator → Settings → Local API") == true)
        #expect(OriginRefusal.busy.body(origin: "x", timeout: .seconds(60))["error"] == "origin_not_allowed")
    }
}
