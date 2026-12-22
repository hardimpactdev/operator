import Foundation
import Observation

/// Owns only the presence of the key and request lifetimes. Drafts live in
/// the secure sheet and never become a setting or the credential for a recording.
@MainActor @Observable
public final class OpenAISetup {
    public private(set) var saved = false
    public private(set) var busy = false
    public private(set) var problem: String?
    public var editing = false
    public private(set) var testing = false
    public private(set) var testResult: String?
    public private(set) var passed = false
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    public init() {}

    public func check(_ client: OpenAIClient, select: (() -> Void)? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        problem = nil
        do {
            saved = try await client.keys.readKey()?.isEmpty == false
            guard !Task.isCancelled else { return }
            if saved { select?() }
            else if select != nil { editing = true }
        } catch { problem = OpenAIError.keychain.message }
    }

    public func save(_ draft: String, client: OpenAIClient, select: () -> Void) async {
        guard !busy else { return }
        cancelTest()
        busy = true
        defer { busy = false }
        do {
            try await client.keys.saveKey(OpenAIClient.validate(draft))
            saved = true
            problem = nil
            editing = false
            select()
        } catch { problem = (error as? OpenAIError ?? .keychain).message }
    }

    public func remove(_ client: OpenAIClient, disable: () -> Void) async {
        guard !busy else { return }
        cancelTest()
        busy = true
        defer { busy = false }
        do {
            try await client.keys.removeKey()
            saved = false
            problem = nil
            disable()
        } catch { problem = OpenAIError.keychain.message }
    }

    public func cancelTest() {
        generation += 1
        request?.cancel()
        request = nil
        testResult = nil
        testing = false
        passed = false
    }

    public func test(_ client: OpenAIClient, draft: String? = nil, mode: OpenAITranscriptionMode = .standard) {
        cancelTest()
        testing = true
        let current = generation
        request = Task { [weak self] in
            do {
                try await client.test(draft: draft, mode: mode)
                guard let self, self.generation == current else { return }
                self.passed = true
                self.testResult = "Connected to OpenAI. Transcription session accepted."
            } catch {
                guard let self, self.generation == current else { return }
                let failure = error as? OpenAIError ?? .service
                if draft == nil && failure == .missing { self.saved = false }
                self.testResult = failure.message
            }
        }
    }
}
