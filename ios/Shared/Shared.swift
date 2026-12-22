import Foundation

/// What the app and the keyboard share. A keyboard extension cannot record, so the app records
/// for it: the keyboard opens the app once (`operator://dictate`), the app keeps the microphone
/// running in the background (a "keyboard session"), and from then on the keyboard starts and
/// stops dictations with Darwin notifications. State and results go through the App Group's
/// UserDefaults, because Darwin notifications carry no data.
enum Shared {
    static let appBundleID = ProductIdentity.appBundleID
    static let appGroup = ProductIdentity.appGroup
    static let defaults = ProductStorage.defaults { UserDefaults(suiteName: appGroup) }
    static let dataFolder = ProductStorage.directory {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }
    static let dictateURL = URL(string: "operator://dictate")!

    /// The app writes this every second while a keyboard session runs; older than
    /// `heartbeatLimit` means no session (the app was suspended or killed).
    static let heartbeatLimit: TimeInterval = 2.5

    enum Key {
        static let heartbeat = "session.heartbeat"
        static let state = "dictation.state"
        static let level = "dictation.level"
        /// One JSON value (`DictationResult`): the id and the text travel together. Separate keys
        /// let the keyboard see a new id while the text is still the cached empty string, mark
        /// that id inserted, and drop the words.
        static let result = "dictation.result"
        /// When a keyboard asked for a dictation (Unix seconds; 0 = none). Kept here, not in the
        /// keyboard's memory: opening the app ends the keyboard process, and a new one must still
        /// insert the result when you come back.
        static let requestedAt = "keyboard.requestedAt"
        /// The keyboard's request, one value: `at` (its `requestedAt`) and `host`, the app it
        /// types into (its bundle id, empty when unknown), so the app reads the host of the
        /// request it starts and never an earlier request's. The handoff URL carries the host
        /// when the keyboard opens the app.
        static let request = "keyboard.request"
        static let error = "dictation.error"
        /// The running dictation is paused (the microphone stays on, nothing is captured).
        static let paused = "dictation.paused"
        /// Seconds captured so far in the running dictation (pauses excluded): the keyboard's timer.
        static let elapsed = "dictation.elapsed"
        /// The Operator server's addresses ("host:port, host:port"), mirrored from the app's Settings
        /// so the keyboard can check the server itself (`ServerCheck`).
        static let serverAddresses = "server.addresses"
        /// Insert phrases while the dictation is still open. Off: the text arrives when it stops,
        /// so a pause spent thinking is not typed out as it happens. On by default.
        static let streamPhrases = "dictation.streamPhrases"
        /// The keyboard's stop tap (its `systemUptime`), written before it posts `.stop`, so the app
        /// can time tap → stop (`tapToStopMs` in `diagnostics.lastDictation`).
        static let stopTapUptime = "keyboard.stopTapUptime"
        static let noteRequestID = "note.requestID"
        /// A new value at each dictation, so a restarted keyboard inserts that dictation's phrases once.
        static let partialEpoch = "dictation.partialEpoch"
        /// JSON list of phrases streamed so far (`[Partial]`).
        static let partials = "dictation.partials"
        /// Paragraphs and lists (the server's layout pass): "off", "apps" (the default: the keyboard
        /// hosts in `layoutApps`) or "everywhere"; `layoutNotes` covers dictations into Operator's own
        /// notes (on by default: a note is replaced whole when it stops).
        static let layout = "dictation.layout"
        static let layoutApps = "dictation.layoutApps"
        static let layoutNotes = "dictation.layoutNotes"
        /// Spoken punctuation: the server turns spoken marks into characters ("base colon 5" →
        /// base:5, "feature slash login" → feature/login). On by default; off sends
        /// `punctuation: false` with each dictation.
        static let spokenPunctuation = "dictation.spokenPunctuation"
    }

    /// Settings → Spoken punctuation (on by default).
    static var spokenPunctuation: Bool { defaults.object(forKey: Key.spokenPunctuation) as? Bool ?? true }

    /// Keyboard hosts laid out by default: mail and chat gain from paragraphs and lists.
    static let defaultLayoutApps = ["com.apple.mobilemail", "net.whatsapp.WhatsApp"]

    /// Whether a dictation for `host` (a keyboard host's bundle id, or Operator for a note) asks
    /// the server to lay the text out in paragraphs and lists.
    static func wantsLayout(host: String?, note: Bool) -> Bool {
        if note { return defaults.object(forKey: Key.layoutNotes) as? Bool ?? true }
        switch defaults.string(forKey: Key.layout) ?? "apps" {
        case "off": return false
        case "everywhere": return true
        default:
            let apps = defaults.stringArray(forKey: Key.layoutApps) ?? defaultLayoutApps
            return host.map { apps.contains($0) } ?? false
        }
    }

    struct Partial: Codable, Equatable {
        var seq: Int
        var text: String
        var language: String?
    }

    static func writePartials(_ items: [Partial]) {
        defaults.set(try? JSONEncoder().encode(items), forKey: Key.partials)
    }

    static func readPartials() -> [Partial] {
        guard let data = defaults.data(forKey: Key.partials) else { return [] }
        return (try? JSONDecoder().decode([Partial].self, from: data)) ?? []
    }

    /// A finished dictation. `text` is only the speech after phrases already typed. `spoken` is
    /// the whole transcript, used when none of those phrases reached the field.
    struct DictationResult: Codable, Equatable {
        var id: String
        var text: String
        var spoken: String
        var language: String?
        var at: TimeInterval
        var publishedUptime: TimeInterval? = nil
    }

    static func writeResult(_ result: DictationResult) {
        guard let data = try? JSONEncoder().encode(result) else { return }
        defaults.set(data, forKey: Key.result)
    }

    static func readResult() -> DictationResult? {
        guard let data = defaults.data(forKey: Key.result) else { return nil }
        return try? JSONDecoder().decode(DictationResult.self, from: data)
    }

    /// Push this process's writes and reload the other process's. The app does this before it
    /// posts `.changed`; the keyboard does it before it reads. Without that, the keyboard keeps
    /// its own cache and a finished dictation sometimes never appears (the server dot stays green).
    static func commit() {
        defaults.synchronize()
    }

    /// What to type when a dictation stops. `tail` is only the speech after phrases already
    /// typed. When none were typed, `spoken` is the whole transcript (it repeats those phrases).
    static func resultToInsert(phrasesInserted: Bool, tail: String, spoken: String) -> String {
        if phrasesInserted { return tail }
        let spoken = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        return spoken.isEmpty ? tail : spoken
    }

    /// `text` as a dictation's result is inserted: without the whitespace after it and one space
    /// before it. A leading line break or list marker stays: a laid-out tail may start a new
    /// paragraph or list item after what was typed.
    static func insertable(_ text: String) -> String {
        var s = Substring(text)
        while let last = s.last, last.isWhitespace { s.removeLast() }
        if s.first == " " { s.removeFirst() }
        return String(s)
    }

    /// `piece` with a leading space when `before` does not already end in whitespace and the
    /// phrase does not open with punctuation.
    static func dictatedInsert(before: String, text: String) -> String {
        let piece = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !piece.isEmpty else { return "" }
        let needsSpace = !(before.last.map { $0.isWhitespace } ?? true) && !(piece.first.map { ".,!?;:".contains($0) } ?? false)
        return (needsSpace ? " " : "") + piece
    }

    static var sessionAlive: Bool {
        Date().timeIntervalSince1970 - defaults.double(forKey: Key.heartbeat) < heartbeatLimit
    }
}

enum DictationState: String {
    case idle, recording, transcribing, error
}

/// Darwin notifications between the app and the keyboard (no payload).
enum Signal: String, CaseIterable {
    case start       // keyboard → app: start recording
    case stop         // keyboard → app: stop and transcribe
    case cancel     // keyboard → app: stop, drop the audio
    case pause       // keyboard → app: pause the capture
    case resume     // keyboard → app: continue the capture
    case saveNote // keyboard → app: save the last result as a note
    case keyboardSetupCheck // app → visible keyboard
    case keyboardSetupPresent
    case keyboardSetupGranted
    case keyboardSetupDenied
    case meter     // app → keyboard: scalar level or clock changed
    case changed   // app → keyboard: state or result changed

    var notificationName: String { ProductIdentity.signalPrefix + rawValue }

    init?(notificationName: String) {
        guard notificationName.hasPrefix(ProductIdentity.signalPrefix) else { return nil }
        self.init(rawValue: String(notificationName.dropFirst(ProductIdentity.signalPrefix.count)))
    }

    func post() {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(notificationName as CFString), nil, nil, true)
    }
}

/// Calls a closure on the main queue for each Darwin notification it observes.
final class SignalObserver {
    private let handler: (Signal) -> Void

    init(_ signals: [Signal], handler: @escaping (Signal) -> Void) {
        self.handler = handler
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        for signal in signals {
            CFNotificationCenterAddObserver(center, observer, { _, observer, name, _, _ in
                guard let observer, let name, let signal = Signal(notificationName: name.rawValue as String) else { return }
                let me = Unmanaged<SignalObserver>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { me.handler(signal) }
            }, signal.notificationName as CFString, nil, .deliverImmediately)
        }
    }

    deinit {
        CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                                Unmanaged.passUnretained(self).toOpaque())
    }
}

/// Is the Operator server there? `GET /health` (no token needed) on every address at once; true as
/// soon as one answers. The keyboard runs this itself (it has Full Access), so it can show the
/// server dot and refuse a dictation before recording into nothing.
enum ServerCheck {
    static func bases(_ addresses: String) -> [URL] {
        addresses.split(separator: ",").compactMap { part -> URL? in
            let address = part.trimmingCharacters(in: .whitespaces)
            return address.isEmpty ? nil : URL(string: address.contains("://") ? address : "http://\(address)")
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 3
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// Diagnostics contain only an address index, HTTP status, or NSError domain/code.
    /// Never include the URL, response body, error description, or userInfo (they can hold secrets).
    static func reachable(addresses: String,
                          diagnostic: (@MainActor @Sendable (String) -> Void)? = nil) async -> Bool {
        let bases = bases(addresses)
        guard !bases.isEmpty else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            for (index, base) in bases.enumerated() {
                group.addTask {
                    do {
                        let (_, response) = try await session.data(from: base.appending(path: "health"))
                        let status = (response as? HTTPURLResponse)?.statusCode
                        await diagnostic?("server health[\(index + 1)]: \(status.map { "HTTP \($0)" } ?? "non-HTTP response")")
                        return status == 200
                    } catch {
                        let error = error as NSError
                        // A successful sibling cancels outstanding probes; that is not a failure.
                        if !Task.isCancelled {
                            let domain = error.domain.unicodeScalars.filter {
                                CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)
                            }.prefix(80).map(String.init).joined()
                            await diagnostic?("server health[\(index + 1)]: \(domain) \(error.code)")
                        }
                        return false
                    }
                }
            }
            for await ok in group where ok { group.cancelAll(); return true }
            return false
        }
    }
}
