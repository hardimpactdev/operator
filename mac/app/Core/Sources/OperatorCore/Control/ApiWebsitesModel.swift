import Foundation
import Observation

/// Settings → Local API: the ask switch, the allowed websites, adding one, and recent activity
/// (port of `src/ApiWebsites.tsx` without the view). `OriginGate` validates entries and keeps
/// the list; the view calls `refresh()` every 2 s so approvals from the prompt and new activity
/// show up.
@MainActor @Observable
public final class ApiWebsitesModel {
    public private(set) var overview = WebsiteOverview()
    /// The website field. Editing it clears the error.
    public var draft = "" { didSet { if draft != oldValue { error = "" } } }
    public private(set) var error = ""
    /// After adding `*.abc.test`: `abc.test`, which the pattern does not cover.
    public private(set) var hint: String?

    @ObservationIgnored private let settings: any WebsiteSettings
    @ObservationIgnored private let product: String

    public init(settings: any WebsiteSettings, product: String = ControlProduct.name) {
        self.settings = settings
        self.product = product
    }

    public func refresh() { overview = settings.overview() }

    public func add(_ text: String) {
        error = ""; hint = nil
        do {
            let entry = try settings.add(text)
            draft = ""
            if let base = Self.patternBase(entry), !overview.allowed.contains(where: { $0.entry == base }) { hint = base }
        } catch { self.error = error.message }
        refresh()
    }
    public func remove(_ entry: String) {
        error = ""
        do { try settings.remove(entry) } catch { self.error = error.message }
        refresh()
    }
    public func setAsk(_ ask: Bool) {
        error = ""
        do { try settings.setAsk(ask) } catch { self.error = error.message }
        refresh()
    }

    public var askDetail: String {
        overview.ask
            ? "A website that is not listed waits up to \(overview.timeoutSeconds) seconds while \(product) asks you."
            : "Websites that are not listed are refused."
    }
    /// Under "Allowed websites" while the list is empty.
    public var allowedDetail: String? { overview.allowed.isEmpty ? "None yet. Websites you allow appear here." : nil }
    public var canAdd: Bool { !draft.trimmingCharacters(in: .whitespaces).isEmpty }
    /// The "Add <hint>" button shows while the field is empty.
    public var offeredHint: String? { canAdd ? nil : hint }
    public var inputDetail: String {
        if !error.isEmpty { return error }
        if let hint { return "That pattern does not include \(hint) itself." }
        return "An origin, a host (any port), or a pattern such as *.test or *.abc.test."
    }
    public var activityDetail: String? { overview.activity.isEmpty ? nil : "Requests since \(product) started" }

    public struct ActivityRow: Sendable, Equatable, Identifiable {
        public var id: String { origin }
        public var origin: String
        public var detail: String
        /// Denied or blocked and not on the list: offer "Allow".
        public var offersAllow: Bool
    }
    public func activityRows(now: Int64 = WebsiteActivityLog.nowMilliseconds()) -> [ActivityRow] {
        let listed = Set(overview.allowed.map(\.entry))
        return overview.activity.map { item in
            let requests = "\(item.count) request\(item.count == 1 ? "" : "s")"
            return ActivityRow(origin: item.origin,
                               detail: "\(Self.label(item.outcome)) · \(requests) · \(Self.ago(item.last, now: now)) · \(item.action)",
                               offersAllow: (item.outcome == .denied || item.outcome == .blocked) && !listed.contains(item.origin))
        }
    }

    public nonisolated static func label(_ outcome: WebsiteActivity.Outcome) -> String {
        switch outcome {
        case .allowed: "Allowed"
        case .token: "Allowed with the token"
        case .waiting: "Waiting for your answer"
        case .denied: "Denied"
        case .blocked: "Blocked"
        }
    }
    /// "just now", "5 min ago", or the time of day.
    public nonisolated static func ago(_ ms: Int64, now: Int64 = WebsiteActivityLog.nowMilliseconds()) -> String {
        let seconds = max(0, Double(now - ms) / 1000)
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        return Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .omitted, time: .shortened)
    }
    /// For a pattern like `*.abc.test`: the domain itself, which the pattern does not cover.
    public nonisolated static func patternBase(_ entry: String) -> String? {
        var host = Substring(entry)
        for scheme in ["http://", "https://"] where host.hasPrefix(scheme) { host = host.dropFirst(scheme.count); break }
        if let colon = host.lastIndex(of: ":"), host[host.index(after: colon)...].allSatisfy(\.isNumber), colon < host.index(before: host.endIndex) {
            host = host[..<colon]
        }
        guard host.hasPrefix("*.") else { return nil }
        let base = host.dropFirst(2)
        return base.contains(".") ? String(base) : nil
    }
}
