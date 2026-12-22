import AuthenticationServices
import Foundation
import UIKit

/// The Operator server's HTTP API (server/README.md "Other dictation apps", server/engine/operator_server/
/// notes.py): transcription and notes, with a client token as `Authorization: Bearer`.
struct OperatorServer {
    struct Failure: LocalizedError {
        let message: String
        var status: Int? = nil
        var requiresSignIn: Bool { status == 401 || status == 403 }
        var errorDescription: String? { message }
    }

    struct Transcript: Decodable {
        let text: String
        let language: String?
        let duration: Double?
        /// Speech after the last streamed phrase. Missing on an uploaded file.
        var tail: String? = nil
        /// How many phrases were streamed. Missing on an uploaded file.
        var partials: Int? = nil
        /// Whether the server's layout changed the text (paragraphs and lists; build 34 servers),
        /// or, from older servers, whether it ran. Missing from servers without the layout.
        var layout: Bool? = nil
        /// Whether the server ran the layout (build 34 servers).
        var layoutRequested: Bool? = nil
    }

    /// How the server lays text out: "note" makes a list of every enumeration (notes dictated in
    /// Operator), "message" only of announced lists (text typed into other apps; the server's
    /// default).
    enum LayoutStyle: String {
        case note, message
    }

    /// Addresses tried in order (Settings: "host:port, host:port"; WireGuard first, then the LAN).
    let bases: [URL]
    let token: String

    /// From Settings; nil until both an address and a token are set.
    @MainActor static var current: OperatorServer? {
        let addresses = UserDefaults.standard.string(forKey: "server.address") ?? ""
        if Shared.defaults.string(forKey: Shared.Key.serverAddresses) != addresses {
            Shared.defaults.set(addresses, forKey: Shared.Key.serverAddresses)  // for the keyboard's ServerCheck
        }
        let token = ServerCredential.shared.token.trimmingCharacters(in: .whitespaces)
        let bases = ServerCheck.bases(addresses)
        return bases.isEmpty || token.isEmpty ? nil : OperatorServer(bases: bases, token: token)
    }

    /// The address that answered last; tried first next time.
    private static let routeKey = "server.lastWorkingRoute"
    private var preferred: URL? {
        let saved = UserDefaults.standard.dictionary(forKey: Self.routeKey)
        guard saved?["bases"] as? [String] == bases.map(\.absoluteString),
              let value = saved?["base"] as? String else { return nil }
        return bases.first { $0.absoluteString == value }
    }

    private func remember(_ base: URL) {
        guard preferred != base else { return }
        // One thread-safe defaults value carries both the address set and the winner.
        UserDefaults.standard.set(["bases": bases.map(\.absoluteString), "base": base.absoluteString],
                                  forKey: Self.routeKey)
    }

    /// Gives up on an address that does not answer within 15 s, so the next one is tried and an
    /// unreachable server shows an error instead of a spinner.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 120
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// A request without its address: `send` puts it on each address in turn.
    private func request(_ path: String, method: String = "GET", query: [URLQueryItem] = []) -> URLRequest {
        var components = URLComponents()
        components.path = path
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func send(_ request: URLRequest, body: Data? = nil, metrics: UploadMetrics? = nil) async throws -> Data {
        var ordered = bases
        if let preferred, let index = ordered.firstIndex(of: preferred) {
            ordered.insert(ordered.remove(at: index), at: 0)
        }
        var lastError: Error = Failure(message: "No server address.")
        for base in ordered {
            var attempt = request
            attempt.url = request.url!.absoluteURL(relativeTo: base)
            do {
                let (data, response) = if let body {
                    try await Self.session.upload(for: attempt, from: body, delegate: metrics)
                } else {
                    try await Self.session.data(for: attempt, delegate: metrics)
                }
                let checked = try check(data, response)
                remember(base)
                return checked
            } catch let error as URLError {
                lastError = Failure(message: "Cannot reach the Operator server at \(base.host ?? "?"): \(error.localizedDescription)")
            }
        }
        throw lastError
    }

    private func check(_ data: Data, _ response: URLResponse) throws -> Data {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONDecoder().decode([String: [String: String]].self, from: data))?["error"]?["message"]
            throw Failure(message: status == 401 || status == 403
                ? "Sign in to your Operator server to continue."
                : message ?? "The server answered \(status).", status: status)
        }
        return data
    }

    /// 16 kHz mono WAV → text (Cohere; Whisper picks the language when none is set).
    func transcribe(wav: Data, language: String?, layout: Bool = false, style: LayoutStyle = .message, metrics: UploadMetrics? = nil) async throws -> Transcript {
        let boundary = "operator-\(UUID().uuidString)"
        var request = request("v1/audio/transcriptions", method: "POST")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("response_format", "verbose_json")
        if let language { field("language", language) }
        if layout {
            field("layout", "true")
            field("style", style.rawValue)
        }
        if !Shared.spokenPunctuation { field("punctuation", "false") }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"dictation.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wav)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        return try JSONDecoder().decode(Transcript.self, from: try await send(request, body: body, metrics: metrics))
    }

    /// `text` laid out in paragraphs and lists after `context`, text already typed that stays as
    /// it is (`/v1/layout`): the upload recovery's layout of what follows the typed phrases.
    func layout(text: String, context: String, language: String?, style: LayoutStyle = .message) async throws -> Transcript {
        var request = request("v1/layout", method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["text": text, "context": context, "style": style.rawValue]
        if let language { body["language"] = language }
        if !Shared.spokenPunctuation { body["punctuation"] = false }
        return try JSONDecoder().decode(Transcript.self, from: try await send(request, body: try JSONSerialization.data(withJSONObject: body)))
    }

    /// How long a silence lasts before the server sends the phrase so far (`dictation.pause`).
    static let phrasePauseKey = "dictation.pause"

    static func phrasePause() -> Double {
        let raw = UserDefaults.standard.double(forKey: phrasePauseKey)
        guard raw > 0 else { return 0.25 }
        return min(3, max(0.2, raw))
    }

    /// Starts streaming a dictation to the address that answered last (`/v1/stream`): the server
    /// hears the recording while it grows, so the stop does not wait for an upload. The pause
    /// and optional fixed language are sent before the samples.
    func stream(pause: Double, language: String?, layout: Bool = false, style: LayoutStyle = .message, live: Bool = true) -> DictationStream {
        let base = preferred ?? bases[0]
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme?.lowercased() == "https" ? "wss" : "ws"
        let prefix = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = prefix + "/v1/stream"
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return DictationStream(request: request, pause: pause, language: language, layout: layout, style: style, live: live)
    }

    struct NotesPage: Decodable {
        let notes: [Note]
        let now: Double
    }

    func notes(since: Double?) async throws -> NotesPage {
        let query = since.map { [URLQueryItem(name: "since", value: String($0))] } ?? []
        return try JSONDecoder().decode(NotesPage.self, from: try await send(request("v1/notes", query: query)))
    }

    func put(_ note: Note) async throws -> Note {
        var request = request("v1/notes/\(note.id.uuidString.lowercased())", method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["text": note.text, "created_at": note.createdAt]
        if let language = note.language { body["language"] = language }
        if let seconds = note.audioSeconds { body["audio_seconds"] = seconds }
        let data = try await send(request, body: try JSONSerialization.data(withJSONObject: body))
        return try JSONDecoder().decode(Note.self, from: data)
    }

    func delete(_ id: UUID) async throws {
        do {
            _ = try await send(request("v1/notes/\(id.uuidString.lowercased())", method: "DELETE"))
        } catch let failure as Failure where failure.message == "no such note" {
            // Never reached the server: nothing to delete.
        }
    }

    struct DictionaryPage: Decodable {
        let words: [DictionaryWord]
        let now: Double
    }

    func dictionary(since: Double?) async throws -> DictionaryPage {
        let query = since.map { [URLQueryItem(name: "since", value: String($0))] } ?? []
        return try JSONDecoder().decode(DictionaryPage.self, from: try await send(request("v1/dictionary", query: query)))
    }

    func put(_ word: DictionaryWord) async throws -> DictionaryWord {
        var request = request("v1/dictionary/\(word.id.uuidString.lowercased())", method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["word": word.word, "apps": word.apps.map { ["id": $0.id, "name": $0.name] }]
        let data = try await send(request, body: try JSONSerialization.data(withJSONObject: body))
        return try JSONDecoder().decode(DictionaryWord.self, from: data)
    }

    func deleteWord(_ id: UUID) async throws {
        do {
            _ = try await send(request("v1/dictionary/\(id.uuidString.lowercased())", method: "DELETE"))
        } catch let failure as Failure where failure.message == "no such word" {
        }
    }
}

private extension URL {
    /// This path and query on `base` (keeping a path prefix in `base`, if any).
    func absoluteURL(relativeTo base: URL) -> URL {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        let own = URLComponents(url: self, resolvingAgainstBaseURL: false)!
        let prefix = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = prefix + "/" + own.path
        components.queryItems = own.queryItems
        return components.url!
    }
}

/// The same device-code sign-in as the Mac app (server/docs/platform.md "Device").
/// The address is the platform (port 12332). Dictation uses that host on the OpenAI port (12331).
enum ServerAccount {
    /// Web sign-in, Settings QR, and an incoming pairing link replace the same app credential.
    @MainActor static var connectionAttempt: Task<Void, Never>? {
        didSet { oldValue?.cancel() }
    }

    static let platformKey = "server.platform"
    static let accountKey = "server.account"

    struct Started {
        var deviceCode: String
        var userCode: String
        var page: URL
        var interval: TimeInterval
        var expiresIn: TimeInterval
    }

    struct SignedIn {
        var token: String
        var label: String
        /// Where to dictate, as the server says (`host:port`, or a URL for https); nil from older servers.
        var speech: String? = nil
    }

    struct Problem: LocalizedError {
        var message: String
        var unauthorized = false
        var errorDescription: String? { message }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// The server's web address from a typed one: `operator.example.com` means https, `192.0.2.7:12332`
    /// (a port) http.
    static func platformURL(_ text: String) throws -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let full = trimmed.contains("://") ? trimmed : (trimmed.contains(":") ? "http://" : "https://") + trimmed
        guard let url = URL(string: full), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            throw Problem(message: "Enter the server address, such as https://operator.example.com.")
        }
        return url
    }

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let scheme = lhs.scheme?.lowercased(), ["http", "https"].contains(scheme),
              scheme == rhs.scheme?.lowercased(), let host = lhs.host?.lowercased(),
              host == rhs.host?.lowercased(), rhs.user == nil, rhs.password == nil else { return false }
        let standardPort = scheme == "https" ? 443 : 80
        return (lhs.port ?? standardPort) == (rhs.port ?? standardPort)
    }

    /// The dictation address for a platform: the same host, OpenAI port 12331.
    static func speechAddress(for platform: String) -> String? {
        guard let url = try? platformURL(platform), let host = url.host else { return nil }
        return "\(host):12331"
    }

    /// A platform address guessed from the first stored dictation address, so the field is one
    /// server rather than the old list of IP addresses.
    static func guessPlatform(from addresses: String) -> String {
        let first = addresses.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !first.isEmpty else { return "" }
        let host: String
        if first.contains("://"), let url = URL(string: first), let name = url.host {
            host = name
        } else {
            host = String(first.split(separator: ":").first ?? Substring(first))
        }
        return host.isEmpty ? "" : "http://\(host):12332"
    }

    private static func deviceKey() -> String {
        let key = "server.deviceKey"
        if let saved = UserDefaults.standard.string(forKey: key), saved.count >= 16 { return saved }
        let made = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(made, forKey: key)
        return made
    }

    private static func endpoint(_ base: URL, _ path: String) throws -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw Problem(message: "Enter the server address, such as https://operator.example.com.")
        }
        components.path = path
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw Problem(message: "Enter the server address, such as https://operator.example.com.")
        }
        return url
    }

    /// Opens the server's own sign-in page in a sheet. Logging in and approving mints a device
    /// token; this returns it once the server has issued it. Cancelling the sheet cancels the sign-in.
    @MainActor static func signIn(platform: String, deviceName: String) async throws -> SignedIn {
        let started = try await start(platform: platform, deviceName: deviceName)
        try Task.checkCancellation()
        let browser = SignInBrowser()
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: SignedIn?.self) { group in
                group.addTask {
                    try await poll(platform: platform, deviceCode: started.deviceCode,
                                   interval: started.interval, expiresIn: started.expiresIn)
                }
                group.addTask {
                    try await browser.open(started.page)
                    return nil // Approval closed the sheet. The token still comes from the poll.
                }
                defer { group.cancelAll(); browser.cancel() }
                for try await signed in group {
                    try Task.checkCancellation()
                    if let signed { return signed }
                }
                throw CancellationError()
            }
        } onCancel: {
            Task { @MainActor in browser.cancel() }
        }
    }

    /// Asks for a code. The sheet opens `page` (the server's login, then the approval).
    static func start(platform: String, deviceName: String) async throws -> Started {
        let base = try platformURL(platform)
        var request = URLRequest(url: try endpoint(base, "/api/devices/authorize"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let body: [String: String] = ["name": deviceName, "platform": "ios", "device_key": deviceKey()]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let json = try await send(request, base: base)
        guard let deviceCode = json["device_code"] as? String, let userCode = json["user_code"] as? String,
              let pageText = json["verification_uri_complete"] as? String, let page = URL(string: pageText),
              sameOrigin(base, page) else {
            throw Problem(message: "Unexpected answer from the server.")
        }
        let interval = (json["interval"] as? NSNumber)?.doubleValue ?? 2
        let expires = (json["expires_in"] as? NSNumber)?.doubleValue ?? 600
        return Started(deviceCode: deviceCode, userCode: userCode, page: page, interval: interval, expiresIn: expires)
    }

    /// Polls until the browser approves, denies, or the code expires.
    static func poll(platform: String, deviceCode: String, interval: TimeInterval, expiresIn: TimeInterval) async throws -> SignedIn {
        let base = try platformURL(platform)
        let until = Date().addingTimeInterval(expiresIn)
        while Date() < until {
            try await Task.sleep(for: .seconds(max(1, interval)))
            try Task.checkCancellation()
            if let signed = try await token(base: base, deviceCode: deviceCode) { return signed }
        }
        throw Problem(message: "The code expired. Sign in again.")
    }

    /// Redeems a server-generated QR after the user confirms the server in Operator.
    static func pair(_ link: PairingLink, deviceName: String) async throws -> SignedIn {
        var request = URLRequest(url: try endpoint(link.platform, "/api/devices/pair"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "code": link.code, "name": deviceName, "platform": "ios", "device_key": deviceKey()
        ])
        let (data, response) = try await session.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let token = json["token"] as? String, !token.isEmpty else {
            throw Problem(message: json["message"] as? String ?? "Couldn’t connect. Generate a new QR code and scan it again.")
        }
        let addresses = (json["addresses"] as? [String] ?? []).compactMap { speech($0) }
        return SignedIn(token: token, label: label(json), speech: addresses.isEmpty ? nil : addresses.joined(separator: ", "))
    }

    /// Keep the speech base exactly as advertised, including any port and path prefix.
    static func speech(_ address: String?) -> String? {
        guard let address, let url = URL(string: address), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        return address
    }

    /// Who this token belongs to, or an unauthorized error when the server rejects it.
    static func who(platform: String, token: String) async throws -> String {
        let base = try platformURL(platform)
        var request = URLRequest(url: try endpoint(base, "/api/devices/me"))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let json = try await send(request, base: base)
        return label(json)
    }

    static func signOut(platform: String, token: String) async {
        guard let base = try? platformURL(platform), let url = try? endpoint(base, "/api/devices/sign-out") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        _ = try? await session.data(for: request)
    }

    private static func token(base: URL, deviceCode: String) async throws -> SignedIn? {
        var request = URLRequest(url: try endpoint(base, "/api/devices/token"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["device_code": deviceCode])
        let (data, response) = try await session.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let token = json["token"] as? String, !token.isEmpty {
            return SignedIn(token: token, label: label(json), speech: speech(json["openai"] as? String))
        }
        switch json["error"] as? String {
        case "authorization_pending", "slow_down":
            return nil
        case "access_denied":
            throw Problem(message: "The sign-in was denied.")
        default:
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 0 { throw Problem(message: "The server does not answer at \(base.host ?? "that address").") }
            throw Problem(message: "The code expired. Sign in again.")
        }
    }

    private static func label(_ json: [String: Any]) -> String {
        let device = (json["device"] as? [String: Any])?["name"] as? String
        return [json["user"] as? String, json["team"] as? String, device].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func send(_ request: URLRequest, base: URL) async throws -> [String: Any] {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw Problem(message: "The server does not answer at \(base.host ?? "that address").")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if status == 401 { throw Problem(message: "Not signed in.", unauthorized: true) }
        guard (200..<300).contains(status) else {
            throw Problem(message: "The server refused the sign-in (\(status)).")
        }
        return json
    }
}

/// The system sign-in sheet (ASWebAuthenticationSession) for the server page.
@MainActor
private final class SignInBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<Void, Error>?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first ?? ASPresentationAnchor()
    }

    func open(_ url: URL) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            continuation = cont
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "operator") { _, error in
                Task { @MainActor in self.finish(error) }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() {
                self.finish(ServerAccount.Problem(message: "The sign-in page did not open."))
            }
        }
    }

    func cancel() {
        session?.cancel()
        finish(CancellationError())
    }

    private func finish(_ error: Error?) {
        guard let cont = continuation else { return }
        continuation = nil
        session = nil
        if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
            cont.resume(throwing: CancellationError())
        } else if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume()
        }
    }
}

/// One dictation streamed to the Operator server while it is recorded (server/engine/operator_server/
/// openai_api.py, `/v1/stream`): samples go in 100 ms messages as they are captured. A pause comes
/// back as a phrase while recording continues; the stop sends how many were captured and waits for
/// the final text. After phrases, the server sends the tail first (`onTail`), then the final text. Any failure (no connection, a lost message, no answer in time) throws, and the
/// app uploads the recording it kept instead.
final class DictationStream: @unchecked Sendable {
    struct Partial: Sendable {
        var text: String
        var language: String?
        var seq: Int
        var samples: Int
    }

    /// The speech after the streamed phrases, sent by the server at the stop before it transcribes
    /// the whole recording (`{"type": "tail"}`; only when phrases were sent). The final result
    /// follows with the same tail and the whole text.
    struct Tail: Sendable {
        var text: String
        var language: String?
        var partials: Int
        var layout: Bool?
        var layoutRequested: Bool?
    }

    /// How long the stop waits for the text before the app uploads the recording instead: 4 s plus
    /// 1% of the recording (the server takes about 0.6 s for 100 s; a 10-minute dictation must not
    /// time out and be transcribed twice).
    static func answerTimeout(samples: Int) -> TimeInterval { 4 + Double(samples) / Recorder.rate * 0.01 }

    /// Called with each phrase, in order, before the final text. Set before capture starts.
    var onPartial: ((Partial) async -> Void)?
    /// Called once with the early tail, after the stop and before the final text. Set before capture starts.
    var onTail: ((Tail) async -> Void)?

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    private let task: URLSessionWebSocketTask
    private let pause: Double
    private let language: String?
    /// Ask the server for paragraphs and lists at the stop (the text and the tail).
    private let layout: Bool
    /// Settings → Spoken punctuation when the dictation started.
    private let punctuation = Shared.spokenPunctuation
    private let style: OperatorServer.LayoutStyle
    /// Stream text on: the phrases are typed or shown while recording. Off (`live: false`): the
    /// server sends no phrase and no tail, only the whole-recording result.
    private let live: Bool
    private let queue = DispatchQueue(label: "com.nckrtl.operator.stream")
    private var pending = Data()
    private var sent = 0
    private var started = false
    private var failure: Error?
    private var receiveTask: Task<Void, Never>?
    private let outcome = Outcome()
    private let timingLock = NSLock()
    private var timing: [String: Double] = [:]
    var timingSnapshot: [String: Double] { timingLock.withLock { timing } }
    private func stamp(_ key: String) {
        timingLock.withLock { timing[key] = ProcessInfo.processInfo.systemUptime }
    }
    private static let messageBytes = 3200  // 100 ms of 16 kHz int16

    init(request: URLRequest, pause: Double, language: String?, layout: Bool = false, style: OperatorServer.LayoutStyle = .message, live: Bool = true) {
        self.pause = pause
        self.language = language
        self.layout = layout
        self.style = style
        self.live = live
        task = Self.session.webSocketTask(with: request)
        stamp("created")
        task.delegate = Opened { [weak self] in self?.stamp("socketOpen") }
        task.resume()
        queue.async { [self] in sendStart() }
        receiveTask = Task { [weak self] in await self?.receive() }
    }

    deinit {
        receiveTask?.cancel()
        task.cancel(with: .goingAway, reason: nil)
    }

    /// A captured chunk (the recorder's audio thread).
    func append(_ samples: [Int16]) {
        queue.async { [self] in
            sendStart()
            samples.withUnsafeBytes { pending.append(contentsOf: $0) }
            if pending.count >= Self.messageBytes { flush() }
        }
    }

    /// The pause and optional fixed language for this dictation, before any samples.
    private func sendStart() {
        guard !started else { return }
        started = true
        var fields: [String: Any] = ["type": "start", "pause": pause]
        if let language { fields["language"] = language }
        if layout {
            fields["layout"] = true
            fields["style"] = style.rawValue
        }
        if !live { fields["live"] = false }
        if !punctuation { fields["punctuation"] = false }
        let body = try! JSONSerialization.data(withJSONObject: fields)
        task.send(.string(String(data: body, encoding: .utf8)!)) { [self] error in
            if let error { queue.async { self.failure = self.failure ?? error } }
        }
    }

    private func flush() {
        guard !pending.isEmpty, failure == nil else { return }
        let data = pending
        pending = Data()
        sent += data.count / 2
        task.send(.data(data)) { [self] error in
            if let error { queue.async { self.failure = self.failure ?? error } } else { stamp("lastAudioSent") }
        }
    }

    /// Sends the rest and the stop (`samples`: how many the recording has), then waits for the text.
    /// The stop itself gives up after 3 s: an open socket that never accepts it used to leave the
    /// keyboard on "writing" with no text and no error. The app then uploads the recording.
    func finish(samples: Int) async throws -> OperatorServer.Transcript {
        stamp("finishRequested")
        try await sendStop(samples: samples)
        stamp("stopSendCompleted") // URLSession completion, not server receipt.
        return try await withThrowingTaskGroup(of: OperatorServer.Transcript.self) { group in
            group.addTask { try await self.outcome.wait() }
            group.addTask {
                try await Task.sleep(for: .seconds(Self.answerTimeout(samples: samples)))
                throw OperatorServer.Failure(message: "The server did not answer the stream in time.")
            }
            defer { group.cancelAll(); task.cancel(with: .goingAway, reason: nil) }
            return try await group.next()!
        }
    }

    /// The dictation was cancelled, or the stream is no longer needed.
    func cancel() {
        receiveTask?.cancel()
        task.cancel(with: .goingAway, reason: nil)
    }

    /// The stop message, or an error. A late send callback cannot resume the wait twice.
    private func sendStop(samples: Int) async throws {
        let gate = Gate()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    gate.arm(continuation)
                    queue.async { [self] in
                        stamp("flushStarted")
                        flush()
                        stamp("flushEnqueued")
                        if let failure { gate.fail(failure); return }
                        guard sent == samples else {
                            gate.fail(OperatorServer.Failure(message: "The stream has \(sent) of \(samples) samples."))
                            return
                        }
                        var fields: [String: Any] = ["type": "stop", "samples": samples]
                        if let language { fields["language"] = language }
                        let stop = try! JSONSerialization.data(withJSONObject: fields)
                        task.send(.string(String(data: stop, encoding: .utf8)!)) { error in
                            if let error { gate.fail(error) } else { gate.succeed() }
                        }
                    }
                }
            }
            group.addTask { [self] in
                try await Task.sleep(for: .seconds(3))
                let error = OperatorServer.Failure(message: "The stream did not take the stop.")
                gate.fail(error)
                task.cancel(with: .goingAway, reason: nil)
                throw error
            }
            defer { group.cancelAll() }
            try await group.next()!
        }
    }

    private func receive() async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let raw: Data
                switch message {
                case .string(let text): raw = Data(text.utf8)
                case .data(let data): raw = data  // a text frame can arrive as data; dropping it lost the result
                }
                guard let fields = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
                      let type = fields["type"] as? String else { continue }
                switch type {
                case "partial":
                    let partial = Partial(text: fields["text"] as? String ?? "", language: fields["language"] as? String,
                                          seq: (fields["seq"] as? NSNumber)?.intValue ?? 0,
                                          samples: (fields["samples"] as? NSNumber)?.intValue ?? 0)
                    await onPartial?(partial)
                case "tail":
                    stamp("tailReceived")
                    let tail = Tail(text: fields["tail"] as? String ?? "", language: fields["language"] as? String,
                                    partials: (fields["partials"] as? NSNumber)?.intValue ?? 0,
                                    layout: fields["layout"] as? Bool, layoutRequested: fields["layoutRequested"] as? Bool)
                    await onTail?(tail)
                case "result":
                    stamp("finalReceived")
                    // An empty `text` is a result (no words); a missing one is not: the caller
                    // uploads the recording instead.
                    guard let text = fields["text"] as? String else {
                        outcome.set(.failure(OperatorServer.Failure(message: "The server's result had no text.")))
                        return
                    }
                    outcome.set(.success(OperatorServer.Transcript(
                        text: text, language: fields["language"] as? String,
                        duration: (fields["duration"] as? NSNumber)?.doubleValue,
                        tail: fields["tail"] as? String, partials: (fields["partials"] as? NSNumber)?.intValue,
                        layout: fields["layout"] as? Bool, layoutRequested: fields["layoutRequested"] as? Bool)))
                    return
                case "error":
                    outcome.set(.failure(OperatorServer.Failure(message: fields["message"] as? String ?? "The stream failed.")))
                    return
                case "ready":
                    stamp("ready")
                default:
                    continue
                }
            } catch {
                outcome.set(.failure(error))
                return
            }
        }
    }

    /// The socket's handshake finished (`socketOpen` in the timing).
    private final class Opened: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
        private let handler: () -> Void
        init(_ handler: @escaping () -> Void) { self.handler = handler }
        func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
            handler()
        }
    }

    /// Resumes one continuation, whether the stop is accepted or the wait gives up first.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var result: Result<Void, Error>?

        func arm(_ continuation: CheckedContinuation<Void, Error>) {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func succeed() { finish(.success(())) }

        func fail(_ error: Error) { finish(.failure(error)) }

        private func finish(_ result: Result<Void, Error>) {
            lock.lock()
            if self.result != nil { lock.unlock(); return }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: result)
        }
    }

    /// The final text, delivered once, whether it arrives before or after `finish` starts waiting.
    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<OperatorServer.Transcript, Error>?
        private var waiter: CheckedContinuation<OperatorServer.Transcript, Error>?

        func set(_ result: Result<OperatorServer.Transcript, Error>) {
            lock.lock()
            if value == nil { value = result }
            let waiter = self.waiter
            let stored = value!
            self.waiter = nil
            lock.unlock()
            waiter?.resume(with: stored)
        }

        func wait() async throws -> OperatorServer.Transcript {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<OperatorServer.Transcript, Error>) in
                    lock.lock()
                    if let value {
                        lock.unlock()
                        continuation.resume(with: value)
                    } else {
                        waiter = continuation
                        lock.unlock()
                    }
                }
            } onCancel: {
                let waiter = self.takeWaiter()
                waiter?.resume(throwing: CancellationError())
            }
        }

        private func takeWaiter() -> CheckedContinuation<OperatorServer.Transcript, Error>? {
            lock.lock()
            defer { lock.unlock() }
            let waiter = self.waiter
            self.waiter = nil
            return waiter
        }
    }
}

/// An upload's URLSessionTaskMetrics, as uptimes (seconds, `ProcessInfo.systemUptime`'s clock) of
/// the last transaction: DNS, connect, request sent, first byte and end. Read after the upload.
final class UploadMetrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Double] = [:]
    var snapshot: [String: Double] { lock.withLock { values } }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let last = metrics.transactionMetrics.last else { return }
        // Dates → uptime: the same offset for every phase of this transaction.
        let offset = ProcessInfo.processInfo.systemUptime - Date().timeIntervalSince1970
        func put(_ key: String, _ date: Date?) { if let date { values[key] = date.timeIntervalSince1970 + offset } }
        lock.withLock {
            values = [:]
            put("uploadFetchStart", last.fetchStartDate)
            put("uploadDNSStart", last.domainLookupStartDate)
            put("uploadDNSEnd", last.domainLookupEndDate)
            put("uploadConnectStart", last.connectStartDate)
            put("uploadConnectEnd", last.connectEndDate)
            put("uploadRequestStart", last.requestStartDate)
            put("uploadRequestEnd", last.requestEndDate)
            put("uploadFirstByte", last.responseStartDate)
            put("uploadEnd", last.responseEndDate)
            values["uploadReusedConnection"] = last.isReusedConnection ? 1 : 0
            values["uploadTransactions"] = Double(metrics.transactionMetrics.count)
        }
    }
}
