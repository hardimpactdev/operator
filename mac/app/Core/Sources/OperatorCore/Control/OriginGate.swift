import Foundation
import Synchronization

/// One origin's recent requests, for Settings → Local API.
public struct WebsiteActivity: Sendable, Equatable, Codable {
    public enum Outcome: String, Sendable, Codable {
        case allowed, token, waiting, denied, blocked
    }
    public var origin: String
    /// Milliseconds since 1970.
    public var last: Int64
    public var count: Int
    /// The last outcome.
    public var outcome: Outcome
    public var action: String
    public init(origin: String, last: Int64, count: Int, outcome: Outcome, action: String) {
        self.origin = origin; self.last = last; self.count = count; self.outcome = outcome; self.action = action
    }
}

/// Recent websites, newest first, at most `limit`, in memory until Operator quits.
public struct WebsiteActivityLog: Sendable, Equatable {
    public static let limit = 30
    public private(set) var items: [WebsiteActivity] = []
    public init() {}

    /// `count`: whether this is a new request (a held request's final outcome is not).
    public mutating func record(_ origin: String, _ outcome: WebsiteActivity.Outcome, action: String, count: Bool, now: Int64 = Self.nowMilliseconds()) {
        if let index = items.firstIndex(where: { $0.origin == origin }) {
            var item = items.remove(at: index)
            item.last = now
            item.count += count ? 1 : 0
            item.outcome = outcome
            item.action = action
            items.insert(item, at: 0)
        } else {
            items.insert(WebsiteActivity(origin: origin, last: now, count: 1, outcome: outcome, action: action), at: 0)
            if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        }
    }
    public static func nowMilliseconds() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }
}

/// Settings → Local API: the allowed list with descriptions, the ask switch, recent activity
/// (Tauri's `control_origins`).
public struct WebsiteOverview: Sendable, Equatable, Codable {
    public struct Allowed: Sendable, Equatable, Codable {
        public var entry: String
        public var detail: String
        public init(entry: String, detail: String) { self.entry = entry; self.detail = detail }
    }
    public var allowed: [Allowed]
    public var ask: Bool
    public var activity: [WebsiteActivity]
    public var timeoutSeconds: Int
    public init(allowed: [Allowed] = [], ask: Bool = true, activity: [WebsiteActivity] = [], timeoutSeconds: Int = 60) {
        self.allowed = allowed; self.ask = ask; self.activity = activity; self.timeoutSeconds = timeoutSeconds
    }
}

/// The website settings Settings → Local API edits. `OriginGate` implements it.
public protocol WebsiteSettings: Sendable {
    func overview() -> WebsiteOverview
    /// Adds an entry; returns its canonical text, or throws the validation message.
    func add(_ text: String) throws(ControlError) -> String
    func remove(_ entry: String) throws(ControlError)
    func setAsk(_ ask: Bool) throws(ControlError)
}

/// The prompt's answer slot: requests from the asked origin wait on it, each with its own deadline.
final class PendingApproval: Sendable {
    private struct State {
        var answer: ApprovalAnswer?
        var waiters: [UInt64: CheckedContinuation<ApprovalAnswer?, Never>] = [:]
        var next: UInt64 = 0
    }
    private let state = Mutex(State())

    /// The answer, or nil when `timeout` passes first.
    func wait(timeout: Duration) async -> ApprovalAnswer? {
        await withCheckedContinuation { continuation in
            let id: UInt64? = state.withLock { state in
                if state.answer != nil { return nil }
                state.next += 1
                state.waiters[state.next] = continuation
                return state.next
            }
            guard let id else {
                continuation.resume(returning: state.withLock { $0.answer })
                return
            }
            Task { [self] in
                try? await Task.sleep(for: timeout)
                expire(id)
            }
        }
    }
    private func expire(_ id: UInt64) {
        state.withLock { $0.waiters.removeValue(forKey: id) }?.resume(returning: nil)
    }
    func finish(_ answer: ApprovalAnswer) {
        let waiters = state.withLock { state in
            state.answer = answer
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume(returning: answer) }
    }
}

/// Lets browser requests in (port of `origins::Gate`).
public final class OriginGate: WebsiteSettings, Sendable {
    public typealias Saver = @Sendable () throws -> Void

    private struct State {
        var entries: [OriginEntry] = []
        var ask = true
        var timeout: Duration = .seconds(60)
        /// Denied origins and their sites, until Operator quits.
        var denied: Set<String> = []
        var deniedSites: Set<String> = []
        /// The open prompt: its origin and answer slot.
        var open: (origin: String, pending: PendingApproval)?
        var activity = WebsiteActivityLog()

        func allows(_ origin: WebOrigin) -> Bool { entries.contains { $0.matches(origin) } }
        mutating func add(_ entry: OriginEntry) -> Bool {
            if entries.contains(entry) { return false }
            entries.append(entry)
            return true
        }
    }
    private let state = Mutex(State())
    private let prompter: Mutex<any ApprovalPrompting>
    private let saver: Mutex<Saver>

    public init(prompter: any ApprovalPrompting = NoApprovalPrompt(), saver: @escaping Saver = {}) {
        self.prompter = Mutex(prompter)
        self.saver = Mutex(saver)
    }

    public func configure(prompter: any ApprovalPrompting, saver: @escaping Saver) {
        self.prompter.withLock { $0 = prompter }
        self.saver.withLock { $0 = saver }
    }
    /// The saved list and switch (control.json). Unreadable entries are skipped.
    public func load(allowed: [String], ask: Bool) {
        let entries = allowed.compactMap { try? OriginEntry.parse($0).get() }
        state.withLock { $0.entries = entries; $0.ask = ask }
    }
    public func settings() -> (allowed: [String], ask: Bool) {
        state.withLock { ($0.entries.map(\.description), $0.ask) }
    }
    public var timeout: Duration {
        get { state.withLock { $0.timeout } }
        set { state.withLock { $0.timeout = newValue } }
    }
    public func setAsk(_ ask: Bool) throws(ControlError) {
        state.withLock { $0.ask = ask }
        try save()
    }
    /// Adds an entry from Settings; returns its canonical text.
    public func add(_ text: String) throws(ControlError) -> String {
        let entry = try OriginEntry.parse(text).get()
        let canonical = entry.description
        guard state.withLock({ $0.add(entry) }) else { throw ControlError("\(canonical) is already in the list.") }
        try save()
        return canonical
    }
    public func remove(_ entry: String) throws(ControlError) {
        let removed = state.withLock { state in
            let before = state.entries.count
            state.entries.removeAll { $0.description == entry }
            return state.entries.count != before
        }
        if removed { try save() }
    }
    /// The allowed list with descriptions, and recent activity, newest first.
    public func overview() -> WebsiteOverview {
        state.withLock { state in
            WebsiteOverview(allowed: state.entries.map { .init(entry: $0.description, detail: $0.detail) }, ask: state.ask,
                            activity: state.activity.items, timeoutSeconds: Int(state.timeout.components.seconds))
        }
    }
    private func save() throws(ControlError) {
        let saver = saver.withLock { $0 }
        do { try saver() } catch let error as ControlError { throw error } catch { throw ControlError("\(error)") }
    }
    /// An origin already on the list, without asking (requests Operator would refuse anyway).
    public func check(_ header: String) -> Result<String, OriginRefusal> {
        guard let origin = WebOrigin(header) else { return .failure(.notWebsite) }
        return state.withLock { $0.allows(origin) } ? .success(origin.description) : .failure(.notAllowed)
    }
    /// A request that carried a valid token (allowed whatever its origin).
    public func noteToken(_ header: String, action: String) {
        guard let origin = WebOrigin(header) else { return }
        state.withLock { $0.activity.record(origin.description, .token, action: action, count: true) }
    }
    /// Closes the open prompt; its requests get 403.
    public func cancelPrompt() {
        prompter.withLock { $0 }.cancel()
    }

    /// Lets a browser request in, or says why not. An unknown origin waits for the prompt (up
    /// to the timeout) when asking is on. Returns the serialized origin for CORS.
    public func admit(_ header: String, action: String) async -> Result<String, OriginRefusal> {
        guard let origin = WebOrigin(header) else { return .failure(.notWebsite) }
        let key = origin.description
        let site = Origins.site(origin.host)
        enum Step { case done(Result<String, OriginRefusal>), wait(PendingApproval, Duration, ApprovalAsk?) }
        let step: Step = state.withLock { state in
            if state.allows(origin) {
                state.activity.record(key, .allowed, action: action, count: true)
                return .done(.success(key))
            }
            if state.denied.contains(key) || site.map({ state.deniedSites.contains($0) }) == true {
                state.activity.record(key, .denied, action: action, count: true)
                return .done(.failure(.denied))
            }
            if !state.ask {
                state.activity.record(key, .blocked, action: action, count: true)
                return .done(.failure(.notAllowed))
            }
            var ask: ApprovalAsk?
            let pending: PendingApproval
            if let open = state.open {
                guard open.origin == key else {
                    state.activity.record(key, .blocked, action: action, count: true)
                    return .done(.failure(.busy))
                }
                pending = open.pending
            } else {
                pending = PendingApproval()
                state.open = (key, pending)
                ask = ApprovalAsk(origin: key, host: origin.host, action: action, site: site)
            }
            state.activity.record(key, .waiting, action: action, count: true)
            return .wait(pending, state.timeout, ask)
        }
        switch step {
        case .done(let result):
            return result
        case .wait(let pending, let timeout, let ask):
            if let ask { startPrompt(ask, origin: origin, pending: pending, timeout: timeout) }
            let answer = await pending.wait(timeout: timeout)
            return state.withLock { state in
                switch answer {
                case .allow, .allowSite:
                    state.activity.record(key, .allowed, action: action, count: false)
                    return .success(key)
                case .deny:
                    state.activity.record(key, .denied, action: action, count: false)
                    return .failure(.denied)
                case .some(.none), nil:
                    state.activity.record(key, .blocked, action: action, count: false)
                    return .failure(.timedOut)
                }
            }
        }
    }

    private func startPrompt(_ ask: ApprovalAsk, origin: WebOrigin, pending: PendingApproval, timeout: Duration) {
        let prompter = prompter.withLock { $0 }
        Task.detached { [self] in
            let answer = await prompter.ask(ask, timeout: timeout)
            let key = origin.description
            let changed = state.withLock { state in
                var changed = false
                switch answer {
                case .allow:
                    changed = state.add(OriginEntry(scheme: origin.scheme, host: .exact(origin.host), port: origin.port))
                case .allowSite(let site):
                    let host = state.add(OriginEntry(scheme: nil, host: .exact(site), port: nil))
                    changed = state.add(OriginEntry(scheme: nil, host: .under(site), port: nil)) || host
                case .deny:
                    state.denied.insert(key)
                    if let site = ask.site { state.deniedSites.insert(site) }
                case .none:
                    break
                }
                if state.open?.origin == key { state.open = nil }
                return changed
            }
            if changed {
                do { try save() } catch { FileHandle.standardError.write(Data("Could not save the allowed websites: \(error)\n".utf8)) }
            }
            pending.finish(answer)
        }
    }
}
