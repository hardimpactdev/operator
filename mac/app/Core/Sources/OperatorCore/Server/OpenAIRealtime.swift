import Foundation

/// Only these messages can leave the client. Never surface server bodies, URLs or request headers.
public enum OpenAIError: Error, Sendable, Equatable {
    case changed, missing, keychain, rejected, access, quota, rate, offline, timeout, service, incomplete

    public var message: String {
        switch self {
        case .changed: "Remote transcription settings changed."
        case .missing: "Add an OpenAI API key in Remote transcription."
        case .keychain: "Operator cannot access the Keychain. Unlock it and try again."
        case .rejected: "OpenAI rejected the API key. Replace it in Remote transcription."
        case .access: "This key cannot use GPT Transcribe. Check model access or replace the key."
        case .quota: "OpenAI quota exhausted. Check your API billing and usage limits."
        case .rate: "OpenAI rate limit reached. Try again shortly."
        case .offline: "Cannot reach OpenAI. Check your connection and try again."
        case .timeout: "OpenAI timed out. Try again."
        case .service: "The OpenAI transcription service failed. Try again."
        case .incomplete: "OpenAI did not return a final transcript. Try again."
        }
    }

    static func classify(_ error: HelperJSON?, status: Int? = nil) -> Self {
        let code = [error?["code"]?.string, error?["type"]?.string, error?["message"]?.string]
            .compactMap { $0 }.joined(separator: " ").lowercased()
        if code.contains("quota") || code.contains("billing") { return .quota }
        if status == 429 || code.contains("rate_limit") || code.contains("rate limit") { return .rate }
        if status == 401 || code.contains("api_key") || code.contains("api key") || code.contains("authentication") { return .rejected }
        if status == 403 || code.contains("model") || code.contains("permission") || code.contains("access") { return .access }
        if status == 408 || status == 504 || code.contains("timeout") { return .timeout }
        return .service
    }
}

public protocol OpenAIKeyStore: Sendable {
    func readKey() async throws -> String?
    func saveKey(_ key: String) async throws
    func removeKey() async throws
}

protocol TranscriptionSocket: Sendable {
    func send(_ message: HelperJSON) async throws
    func receive() async throws -> HelperJSON
    func close()
}

private final class FixedOrigin: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class OpenAISocket: TranscriptionSocket {
    let session: URLSession
    let task: URLSessionWebSocketTask

    init(key: String) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        session = URLSession(configuration: config, delegate: FixedOrigin(), delegateQueue: nil)
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        task = session.webSocketTask(with: request)
        task.resume()
    }

    private func failure(_ error: Error) -> OpenAIError {
        if let status = (task.response as? HTTPURLResponse)?.statusCode, status >= 300 {
            return .classify(nil, status: status)
        }
        if (error as? URLError)?.code == .timedOut { return .timeout }
        return .offline
    }

    func send(_ message: HelperJSON) async throws {
        do { try await task.send(.string(try message.encodedLine())) }
        catch { throw failure(error) }
    }

    func receive() async throws -> HelperJSON {
        let message: URLSessionWebSocketTask.Message
        do { message = try await task.receive() }
        catch { throw failure(error) }
        switch message {
        case .string(let text): return try HelperJSON.parse(text)
        case .data(let data): return try JSONDecoder().decode(HelperJSON.self, from: data)
        @unknown default: throw OpenAIError.service
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

public struct OpenAIClient: Sendable {
    public let keys: any OpenAIKeyStore
    var connect: @Sendable (String) -> any TranscriptionSocket = { OpenAISocket(key: $0) }
    var setupTimeout: Duration = .seconds(12)

    public init(keys: any OpenAIKeyStore) { self.keys = keys }

    public static func validate(_ value: String) throws -> String {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw OpenAIError.missing }
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw OpenAIError.rejected }
        return key
    }

    static func keywords(_ words: [String]) -> [String] {
        var seen = Set<String>()
        return words.compactMap { word in
            guard word.rangeOfCharacter(from: .controlCharacters.union(.newlines).union(.init(charactersIn: "<>"))) == nil else { return nil }
            let term = word.trimmingCharacters(in: .whitespaces)
            guard !term.isEmpty, !term.contains("=>"), !term.contains("→"), seen.insert(term.lowercased()).inserted else { return nil }
            return term
        }
    }

    static func update(mode: OpenAITranscriptionMode = .standard, english: Bool, keywords: [String]) -> HelperJSON {
        var transcription: [String: HelperJSON] = ["model": .string(mode.model)]
        if english { transcription["languages"] = ["en"] }
        if !keywords.isEmpty { transcription["keywords"] = .array(keywords.map(HelperJSON.string)) }
        return ["type": "session.update", "session": ["type": "transcription", "audio": ["input": [
            "format": ["type": "audio/pcm", "rate": 24000], "turn_detection": .null, "transcription": .object(transcription)
        ]]]]
    }

    public func test(draft: String? = nil, mode: OpenAITranscriptionMode = .standard) async throws {
        _ = try await run(draft: draft, mode: mode, recording: nil, english: false, words: [], preview: nil)
    }

    func run(draft: String? = nil, mode: OpenAITranscriptionMode = .standard, recording: OpenAIRecording?, english: Bool, words: [String],
             preview: (@Sendable (String) async -> Void)?) async throws -> String {
        let key: String
        if let draft { key = try Self.validate(draft) }
        else { key = try Self.validate(try await keys.readKey() ?? "") }
        try Task.checkCancellation()
        let socket = connect(key)
        defer { socket.close() }
        return try await withTaskCancellationHandler {
            try await configure(socket, mode: mode, english: english, words: words)
            try Task.checkCancellation()
            guard let recording else { return "" }
            return try await recording.stream(socket, mode: mode, preview: preview)
        } onCancel: { socket.close() }
    }

    private func configure(_ socket: any TranscriptionSocket, mode: OpenAITranscriptionMode, english: Bool, words: [String]) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await Task.sleep(for: setupTimeout)
                throw OpenAIError.timeout
            }
            group.addTask {
                var hints = Self.keywords(words)
                var hintEnglish = english
                try await socket.send(Self.update(mode: mode, english: hintEnglish, keywords: hints))
                while !Task.isCancelled {
                    let event = try await socket.receive()
                    switch event["type"]?.string {
                    case "session.updated":
                        let session = event["session"]
                        let input = session?["audio"]?["input"]
                        guard session?["type"]?.string == "transcription",
                              input?["transcription"]?["model"]?.string == mode.model,
                              input?["turn_detection"]?.isNull != false,
                              input?["format"]?["rate"]?.int == 24000,
                              input?["format"]?["type"]?.string == "audio/pcm" else { throw OpenAIError.service }
                        return
                    case "error":
                        let error = event["error"]
                        let detail = ["param", "message", "code"].compactMap { error?[$0]?.string }.joined().lowercased()
                        if !hints.isEmpty && detail.contains("keyword") { hints = [] }
                        else if hintEnglish && detail.contains("language") { hintEnglish = false }
                        else { throw OpenAIError.classify(error) }
                        try await socket.send(Self.update(mode: mode, english: hintEnglish, keywords: hints))
                    default: continue
                    }
                }
                throw CancellationError()
            }
            defer { group.cancelAll() }
            do { try await group.next() }
            catch {
                socket.close()
                throw error
            }
        }
    }
}
