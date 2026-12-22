import Foundation
import Synchronization
import Testing
@testable import OperatorCore

/// The gate side of Settings → Local API: a list, the ask switch, activity, and a refusal.
final class FakeWebsiteSettings: WebsiteSettings {
    struct State { var allowed: [String]; var ask: Bool; var activity: [WebsiteActivity]; var calls: [String] = [] }
    let state: Mutex<State>
    init(now: Int64) {
        state = Mutex(State(allowed: ["http://tool.test:8000", "*.abc.test"], ask: true, activity: [
            WebsiteActivity(origin: "http://tool.test:8000", last: now, count: 3, outcome: .allowed, action: "start dictation"),
            WebsiteActivity(origin: "https://evil.example", last: now - 5 * 60_000, count: 1, outcome: .denied, action: "read the dictation status"),
        ]))
    }
    func overview() -> WebsiteOverview {
        state.withLock { s in WebsiteOverview(allowed: s.allowed.map { .init(entry: $0, detail: "covers \($0)") }, ask: s.ask, activity: s.activity, timeoutSeconds: 60) }
    }
    func add(_ text: String) throws(ControlError) -> String {
        let entry = text.trimmingCharacters(in: .whitespaces).lowercased()
        try state.withLock { (s: inout State) throws(ControlError) in
            s.calls.append("add \(entry)")
            if entry == "*.com" { throw ControlError("*.com would allow websites of many owners. Use at least *.example.com.") }
            if s.allowed.contains(entry) { throw ControlError("\(entry) is already in the list.") }
            s.allowed.append(entry)
        }
        return entry
    }
    func remove(_ entry: String) throws(ControlError) { state.withLock { $0.calls.append("remove \(entry)"); $0.allowed.removeAll { $0 == entry } } }
    func setAsk(_ ask: Bool) throws(ControlError) { state.withLock { $0.calls.append("ask \(ask)"); $0.ask = ask } }
    var allowed: [String] { state.withLock { $0.allowed } }
    var calls: [String] { state.withLock { $0.calls } }
}

// Port of scripts/api-websites.test.tsx (src/ApiWebsites.tsx), by name.
@MainActor @Suite struct ApiWebsitesTests {
    let now = WebsiteActivityLog.nowMilliseconds()
    let settings: FakeWebsiteSettings
    let model: ApiWebsitesModel
    init() {
        settings = FakeWebsiteSettings(now: now)
        model = ApiWebsitesModel(settings: settings)
        model.refresh()
    }
    func row(_ origin: String) -> ApiWebsitesModel.ActivityRow? { model.activityRows(now: now).first { $0.origin == origin } }

    @Test func shows_the_ask_switch_the_allowed_list_with_descriptions_and_the_activity() {
        #expect(model.overview.ask)
        #expect(model.overview.allowed.map(\.entry) == ["http://tool.test:8000", "*.abc.test"])
        #expect(model.overview.allowed.first { $0.entry == "*.abc.test" }?.detail == "covers *.abc.test")
        #expect(row("https://evil.example")?.detail == "Denied · 1 request · 5 min ago · read the dictation status")
        #expect(row("https://evil.example")?.offersAllow == true)
        // Allowed origins get no Allow button.
        #expect(row("http://tool.test:8000")?.offersAllow == false)
        #expect(row("http://tool.test:8000")?.detail == "Allowed · 3 requests · just now · start dictation")
        #expect(model.askDetail == "A website that is not listed waits up to 60 seconds while Operator asks you.")
        #expect(model.allowedDetail == nil)
        #expect(model.activityDetail == "Requests since Operator started")
    }

    @Test func the_ask_switch_saves() {
        model.setAsk(false)
        #expect(settings.calls == ["ask false"])
        #expect(model.overview.ask == false)
        #expect(model.askDetail == "Websites that are not listed are refused.")
    }

    @Test func removing_an_entry() {
        model.remove("http://tool.test:8000")
        #expect(settings.calls == ["remove http://tool.test:8000"])
        #expect(!model.overview.allowed.contains { $0.entry == "http://tool.test:8000" })
        // It stays in the activity; its last request was allowed, so it offers no Allow button.
        #expect(row("http://tool.test:8000")?.offersAllow == false)
    }

    @Test func adding_validates_in_rust_and_shows_the_reason() {
        #expect(!model.canAdd)
        model.draft = "*.com"
        #expect(model.canAdd)
        model.add(model.draft)
        #expect(model.inputDetail.contains("Use at least *.example.com"))
        #expect(model.draft == "*.com")
        // Editing clears the message; adding again works.
        model.draft = "http://myapp.test:8000"
        #expect(model.error.isEmpty)
        model.add(model.draft)
        #expect(settings.allowed.contains("http://myapp.test:8000"))
        #expect(model.draft == "")
        #expect(model.overview.allowed.contains { $0.entry == "http://myapp.test:8000" })
        #expect(model.inputDetail == "An origin, a host (any port), or a pattern such as *.test or *.abc.test.")
    }

    @Test func a_subdomain_pattern_offers_the_domain_itself() {
        model.draft = "*.shop.test"
        model.add(model.draft)
        #expect(model.inputDetail == "That pattern does not include shop.test itself.")
        #expect(model.offeredHint == "shop.test")
        model.add("shop.test")
        #expect(Array(settings.allowed.suffix(2)) == ["*.shop.test", "shop.test"])
        #expect(model.offeredHint == nil)
        // *.test has no domain to offer.
        model.draft = "*.test"
        model.add(model.draft)
        #expect(model.offeredHint == nil)
    }

    @Test func allowing_a_denied_website_from_the_activity_list() {
        model.add("https://evil.example")
        #expect(settings.allowed.contains("https://evil.example"))
        #expect(row("https://evil.example")?.offersAllow == false)
    }

    @Test func helpers() {
        #expect(ApiWebsitesModel.ago(1_000_000, now: 1_030_000) == "just now")
        #expect(ApiWebsitesModel.ago(0, now: 125_000) == "2 min ago")
        #expect(ApiWebsitesModel.patternBase("*.abc.test") == "abc.test")
        #expect(ApiWebsitesModel.patternBase("https://*.abc.test:8443") == "abc.test")
        #expect(ApiWebsitesModel.patternBase("*.test") == nil)
        #expect(ApiWebsitesModel.patternBase("http://abc.test") == nil)
    }

    @Test func with_the_real_gate() throws {
        let gate = OriginGate()
        let model = ApiWebsitesModel(settings: gate)
        model.refresh()
        #expect(model.allowedDetail == "None yet. Websites you allow appear here.")
        model.add("*.Abc.test")
        #expect(model.overview.allowed == [.init(entry: "*.abc.test", detail: "Sites under .abc.test, not abc.test itself · http and https · any port")])
        #expect(model.offeredHint == "abc.test")
        model.add("*")
        #expect(model.error.hasPrefix("* would allow every website"))
    }
}
