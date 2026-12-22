import Foundation

/// The platform's code for a sign-in (`server_sign_in_start`).
public struct SignInCode: Sendable, Equatable {
    public var deviceCode: String
    /// What the user compares or enters on the approval page, e.g. "WDJB-MJHT".
    public var userCode: String
    /// The approval page on the platform the user entered, with the code filled in.
    public var page: URL
    /// Seconds between polls (at least 1).
    public var interval: Double
    /// Seconds until the code expires.
    public var expiresIn: Double
    /// The name this Mac signed in with.
    public var name: String

    public init(deviceCode: String, userCode: String, page: URL, interval: Double = 2, expiresIn: Double = 600, name: String = "Mac") {
        self.deviceCode = deviceCode; self.userCode = userCode; self.page = page
        self.interval = interval; self.expiresIn = expiresIn; self.name = name
    }
}

/// A finished sign-in: the token (already in the Keychain), who, and the single engine endpoint.
public struct SignedIn: Sendable, Equatable {
    public var token: String
    public var account: ServerAccount
    public var address: String
    public init(token: String, account: ServerAccount, address: String) {
        self.token = token; self.account = account; self.address = address
    }
}

/// One poll (`server_sign_in_poll`).
public enum SignInPoll: Sendable, Equatable {
    case pending, denied, expired
    case approved(SignedIn)
}

/// Signing this Mac in to an Operator platform (server/docs/platform.md "Device"), its Dictionary
/// sync and transcript upload: a port of `server_account.rs` over a transport and a secret store.
public struct ServerAccountClient: Sendable {
    public let transport: any ServerTransport
    public let tokens: DeviceTokens
    /// This Mac's key and name; reading the hardware UUID can fail.
    public let identity: @Sendable () throws(ServerAccountError) -> DeviceIdentity

    public init(transport: any ServerTransport, tokens: DeviceTokens,
                identity: @escaping @Sendable () throws(ServerAccountError) -> DeviceIdentity) {
        self.transport = transport; self.tokens = tokens; self.identity = identity
    }

    // MARK: Sign in

    /// Asks the platform for a code. Only an approval page on the platform the user entered is accepted.
    public func start(platform: String) async throws(ServerAccountError) -> SignInCode {
        let base = try ServerAddresses.platform(platform)
        let device = try identity()
        let response = try await send(ServerRequest(.post, try ServerAddresses.endpoint(base, "/api/devices/authorize"),
                                                    body: ["name": .string(device.name), "platform": "mac", "device_key": .string(device.key)]),
                                      unreachable: "The platform does not answer at \(base.absoluteString). Check the address and the network, then try again.")
        guard response.isSuccess else { throw ServerAccountError("The platform refused the sign-in (\(response.status))") }
        let unexpected = ServerAccountError("Unexpected answer from the platform")
        guard let body = response.body?.object, let pageText = body["verification_uri_complete"]?.string,
              let page = URL(string: pageText), let pageOrigin = ServerAddresses.origin(page),
              pageOrigin == ServerAddresses.origin(base),
              let deviceCode = body["device_code"]?.string, let userCode = body["user_code"]?.string else { throw unexpected }
        return SignInCode(deviceCode: deviceCode, userCode: userCode, page: page,
                          interval: max(1, body["interval"]?.double ?? 2), expiresIn: body["expires_in"]?.double ?? 600, name: device.name)
    }

    /// One poll: pending, denied or expired; once approved the token goes to the Keychain.
    public func poll(platform: String, deviceCode: String) async throws(ServerAccountError) -> SignInPoll {
        let base = try ServerAddresses.platform(platform)
        let response = try await send(ServerRequest(.post, try ServerAddresses.endpoint(base, "/api/devices/token"),
                                                    body: ["device_code": .string(deviceCode)]),
                                      unreachable: "The platform does not answer at \(base.absoluteString). Check the address and the network, then try again.")
        guard let body = response.body?.object else { throw ServerAccountError("Unexpected answer from the platform") }
        guard let token = body["token"]?.string else {
            switch body["error"]?.string {
            case "authorization_pending", "slow_down": return .pending
            case "access_denied": return .denied
            default: return .expired
            }
        }
        guard response.isSuccess, !token.isEmpty else { throw ServerAccountError("The platform refused the sign-in.") }
        let address = (body["addresses"]?.array ?? []).compactMap(\.string).first ?? ""
        _ = try ServerAddresses.engine(address)
        guard !Task.isCancelled else { throw ServerAccountError("Sign-in cancelled.") }
        try tokens.save(token)
        let account = ServerAccount(user: body["user"]?.string ?? "", team: body["team"]?.string ?? "",
                                    device: body["device"]?["name"]?.string ?? "")
        return .approved(SignedIn(token: token, account: account, address: address))
    }

    /// Signs out: the platform drops the device (best effort), the Keychain forgets the token.
    public func signOut(platform: String) async {
        let token = tokens.read()
        // Forget synchronously, before awaiting revocation of this captured token.
        // An old sign-out response must never erase a subsequent sign-in.
        tokens.forget()
        if let base = try? ServerAddresses.platform(platform), let token,
           let url = try? ServerAddresses.endpoint(base, "/api/devices/sign-out") {
            _ = try? await transport.send(ServerRequest(.post, url, bearer: token))
        }
    }

    // MARK: Dictionary and transcripts

    /// One Dictionary call on the engine's OpenAI port, with the status and the body as they came.
    public func dictionary(address: String, token: String, _ call: DictionaryCall) async throws(ServerAccountError) -> ServerResponse {
        let path = try ServerAddresses.dictionaryPath(call)
        let base = try ServerAddresses.dictionaryBase(address)
        guard var components = URLComponents(url: base.appending(path: String(path.dropFirst())), resolvingAgainstBaseURL: true) else {
            throw ServerAccountError("The server address is not valid.")
        }
        var method = ServerRequest.Method.get
        var body: HelperJSON?
        switch call {
        case .list(let since):
            if let since { components.percentEncodedQuery = "since=\(Self.number(since))" }
        case .put(_, let word):
            method = .put
            body = ["word": .string(word), "apps": []]
        case .delete:
            method = .delete
        }
        guard let url = components.url else { throw ServerAccountError("The server address is not valid.") }
        return try await send(ServerRequest(method, url, bearer: token.trimmingCharacters(in: .whitespaces), body: body),
                              unreachable: "Cannot reach the Operator server.")
    }

    /// Sends a final dictation to the platform's history with the Keychain token.
    public func upload(platform: String, _ transcript: TranscriptUpload, authorizedToken: String? = nil) async throws(ServerAccountError) {
        let base = try ServerAddresses.platform(platform)
        guard !Task.isCancelled, let token = authorizedToken ?? tokens.read() else { throw ServerAccountError("Sign in to use the server.") }
        let response = try await send(ServerRequest(.post, try ServerAddresses.endpoint(base, "/api/devices/transcripts"),
                                                    bearer: token, body: transcript.json),
                                      unreachable: "Cannot reach the Operator server.")
        guard response.isSuccess else { throw ServerAccountError("Could not save the transcript (\(response.status))") }
    }

    // MARK: Helpers

    private func send(_ request: ServerRequest, unreachable: String) async throws(ServerAccountError) -> ServerResponse {
        do { return try await transport.send(request) } catch { throw ServerAccountError(unreachable) }
    }

    /// A number as Rust's `Display` writes an f64: whole numbers without a fraction.
    static func number(_ value: Double) -> String {
        if value.rounded() == value, abs(value) < 9e15 { return String(Int64(value)) }
        return String(value)
    }
}

/// A final dictation for the platform's history (`server_transcript`'s payload): the recording ID,
/// the text, where it went, the time, the language, the audio length and the transcription time.
public struct TranscriptUpload: Sendable, Equatable {
    public var sourceID: String
    public var text: String
    public var created: String
    public var application: String?
    public var applicationID: String?
    public var language: String
    public var audioSeconds: Double
    public var transcriptionSeconds: Double

    public init(_ run: DictationRunRecord) {
        sourceID = run.id; text = run.text; created = run.created
        application = run.appName; applicationID = run.appId
        language = run.language; audioSeconds = run.duration; transcriptionSeconds = run.seconds
    }

    public var json: HelperJSON {
        [
            "source_id": .string(sourceID), "text": .string(text), "created_at": .string(created),
            "application": application.map(HelperJSON.string) ?? .null,
            "application_id": applicationID.map(HelperJSON.string) ?? .null,
            "language": .string(language), "audio_seconds": .number(audioSeconds),
            "transcription_seconds": .number(transcriptionSeconds),
        ]
    }
}

extension DictationRunRecord {
    /// A finished dictation made outside the coordinator (the demo's practice dictation, tests).
    public init(dictation id: String, text: String, created: String, language: String = "en", seconds: Double = 0, duration: Double = 0,
                model: String = "cohere-transcribe", appId: String? = nil, appName: String? = nil) {
        self.init(id: id, mode: .dictation, model: model, text: text, seconds: seconds, duration: duration, language: language,
                  created: created, appId: appId, appName: appName)
    }
}
