import Foundation
import Synchronization
import Testing
@testable import OperatorCore

private actor FixtureKeys: OpenAIKeyStore {
    var key: String?
    var locked = false
    init(_ key: String? = "fixture-only") { self.key = key }
    func lock(_ value: Bool) { locked = value }
    func readKey() throws -> String? {
        guard !locked else { throw OpenAIError.keychain }
        return key
    }
    func saveKey(_ key: String) throws {
        guard !locked else { throw OpenAIError.keychain }
        self.key = key
    }
    func removeKey() throws {
        guard !locked else { throw OpenAIError.keychain }
        key = nil
    }
}

private final class FixtureSocket: TranscriptionSocket {
    private let events = AsyncStream.makeStream(of: HelperJSON.self)
    private let writes = Mutex<[HelperJSON]>([])
    private let ended = Mutex(false)
    var closed: Bool { ended.withLock { $0 } }
    var sent: [HelperJSON] { writes.withLock { $0 } }
    var types: [String] { sent.compactMap { $0["type"]?.string } }
    var pcm: Data {
        sent.reduce(into: Data()) { data, message in
            if let encoded = message["audio"]?.string { data.append(Data(base64Encoded: encoded)!) }
        }
    }
    func send(_ message: HelperJSON) async throws { writes.withLock { $0.append(message) } }
    func receive() async throws -> HelperJSON {
        for await event in events.stream { return event }
        throw OpenAIError.offline
    }
    func close() { ended.withLock { $0 = true }; events.continuation.finish() }
    func reply(_ event: HelperJSON) { events.continuation.yield(event) }
    func accept(_ mode: OpenAITranscriptionMode = .standard) {
        reply(["type": "session.created"])
        reply(["type": "session.updated", "session": OpenAIClient.update(mode: mode, english: false, keywords: [])["session"]!])
    }
    func delta(_ text: String) {
        reply(["type": "conversation.item.input_audio_transcription.delta", "item_id": "mine", "delta": .string(text)])
    }
    func complete(_ text: String, id: String = "mine") {
        reply(["type": "conversation.item.input_audio_transcription.completed", "item_id": .string(id), "transcript": .string(text)])
    }
    func commit(_ id: String = "mine") { reply(["type": "input_audio_buffer.committed", "item_id": .string(id)]) }
}

@MainActor
struct OpenAITranscriptionTests {
    private func client(_ socket: FixtureSocket, keys: FixtureKeys = FixtureKeys()) -> OpenAIClient {
        var client = OpenAIClient(keys: keys)
        client.connect = { _ in socket }
        return client
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw OpenAIError.timeout
    }

    @Test func migrationAndIsolation() throws {
        for enabled in [false, true] {
            var profile = Settings()
            let legacy = ServerSettings(json: ["enabled": .bool(enabled), "addresses": .string("host:80, other:81"),
                "platform": .string("https://example.test"), "account": .object(["user": .string("Fixture"), "device": .string("Mac"), "team": .string("Test")])])
            #expect(legacy.usesOperator == enabled && !legacy.usesOpenAI)
            #expect(legacy.address == "host:80")
            profile.server = legacy
            profile.server.provider = .openAI
            let data = try JSONEncoder().encode(profile)
            let saved = try JSONDecoder().decode(Settings.self, from: data)
            let runtime = DictationSettings(saved, dictionaryEnabled: true, memoryBytes: 32 << 30, deviceToken: "fixture-only")
            #expect(runtime.openAI == enabled)
            #expect(!runtime.server.uploadsTranscripts && runtime.server.command == ServerCommand())
            #expect(!String(decoding: data, as: UTF8.self).contains("fixture-only"))
            profile.server = saved.server
            profile.server.provider = .selfHosted
            #expect(profile.server == legacy)
        }
    }

    @Test func standardIsDefaultAndModeSurvivesAProviderChange() throws {
        var settings = Settings()
        #expect(!settings.server.enabled && settings.server.openAIMode == .standard)
        #expect(ServerSettings(json: ["provider": .string("openAI")]).openAIMode == .standard)
        #expect(ServerSettings(json: ["openAIMode": .string("future")]).openAIMode == .standard)
        settings.server.enabled = true
        settings.server.provider = .openAI
        settings.server.openAIMode = .live
        settings.server.provider = .selfHosted
        let data = try JSONEncoder().encode(settings)
        var saved = try JSONDecoder().decode(Settings.self, from: data)
        #expect(saved.server.usesOperator && saved.server.openAIMode == .live)
        saved.server.provider = .openAI
        let runtime = DictationSettings(saved, dictionaryEnabled: true, memoryBytes: 32 << 30)
        #expect(runtime.openAI && runtime.openAIMode == .live && !runtime.streamText)
    }

    @Test(arguments: OpenAITranscriptionMode.allCases)
    func testsConfigureOnlyTheChosenMode(_ mode: OpenAITranscriptionMode) async throws {
        let socket = FixtureSocket()
        socket.accept(mode)
        try await client(socket).test(mode: mode)
        #expect(socket.sent == [OpenAIClient.update(mode: mode, english: false, keywords: [])])
        let transcription = socket.sent.first?["session"]?["audio"]?["input"]?["transcription"]
        #expect(transcription?["model"]?.string == mode.model)
        #expect(transcription?["keywords"] == nil && transcription?["languages"] == nil)
        let wrong = FixtureSocket()
        wrong.accept(mode == .live ? .standard : .live)
        do {
            try await client(wrong).test(mode: mode)
            Issue.record("Mismatched model was accepted")
        } catch { #expect(error as? OpenAIError == .service) }
    }

    @Test(arguments: [true, false])
    func standardShowsOnlyCommittedPhrasesAndKeepsTheOriginalMode(_ preview: Bool) async throws {
        let socket = FixtureSocket(), h = begin(socket, mode: .standard, preview: preview)
        try await wait { !socket.pcm.isEmpty }
        let id = h.recordID
        #expect(socket.sent.first == OpenAIClient.update(mode: .standard, english: false, keywords: ["Scoped", "Global"]))
        h.pause(id, ["cutSample": 8000, "sentenceCut": true])
        h.pause("unrelated", ["cutSample": 9000])
        socket.delta("ignored")
        await h.settle()
        #expect(h.c.liveText.isEmpty && !socket.types.contains("input_audio_buffer.commit"))
        h.c.settings.openAIMode = .live
        h.pause(id, ["cutSample": 12000])
        h.pause(id, ["cutSample": 12000])
        try await wait { socket.types.last == "input_audio_buffer.commit" }
        socket.commit("first")
        socket.complete("First phrase.", id: "first")
        if preview { try await wait { h.c.overlay.text == "First phrase." } }
        else { await h.settle(); #expect(h.c.overlay.text.isEmpty) }
        #expect(h.commands("paste").isEmpty && h.commands("preparePause").isEmpty)
        h.control("stop"); h.audio(["speechEnd": 16000])
        try await wait { socket.types.filter { $0 == "input_audio_buffer.commit" }.count == 2 }
        socket.commit("last")
        socket.complete("Discard duplicate.", id: "first")
        socket.complete("Second phrase.", id: "last")
        try await wait { h.commands("transcribe").count == 1 }
        let command = try #require(h.commands("transcribe").first)
        #expect(command["model"] == "gpt-transcribe")
        #expect(command["openAITranscript"] == "First phrase. Second phrase.")
        #expect(socket.pcm.count == 48000)
        h.result(id, "Final.")
        #expect(h.commands("paste").count == 1 && h.runs.runs.first?.model == "gpt-transcribe")
        #expect(h.uploader.uploads.isEmpty)
    }

    @Test func standardOrdersFinalsAcrossDelayedFramesAndReplayedAudio() async throws {
        let socket = FixtureSocket(), recording = OpenAIRecording()
        let c = client(socket)
        let task = Task { try await c.run(recording: recording, english: false, words: [], preview: nil) }
        let bytes = (0..<48000).map { Int16($0 % 12345) }.withUnsafeBytes { Data($0) }
        recording.append(offset: 0, pcm: bytes.prefix(32000))
        recording.pause(at: 12000)
        recording.pause(at: 30000)
        recording.stop(samples: 48000)
        recording.append(offset: 0, pcm: bytes)
        socket.accept()
        try await wait { socket.types.filter { $0 == "input_audio_buffer.commit" }.count == 3 }
        var lengths: [Int] = [], total = 0
        for message in socket.sent {
            if let audio = message["audio"]?.string { total += Data(base64Encoded: audio)!.count }
            if message["type"] == "input_audio_buffer.commit" { lengths.append(total) }
        }
        #expect(lengths == [36000, 90000, 144000])
        var expected = Data()
        for span in [0..<24000, 24000..<60000, 60000..<96000] {
            var converter = PCM24()
            expected.append(converter.convert(bytes[span], flush: true))
        }
        #expect(socket.pcm == expected)
        socket.commit("one"); socket.commit("one"); socket.commit("two")
        socket.complete("third", id: "three"); socket.commit("three")
        socket.complete("second", id: "two"); socket.complete("first", id: "one")
        #expect(try await task.value == "first second third")
    }

    @Test func stoppingDuringAPauseDoesNotCommitTrailingNoise() async throws {
        let socket = FixtureSocket(), h = begin(socket, mode: .standard)
        h.pause(h.recordID, ["cutSample": 12000])
        try await wait { socket.types.last == "input_audio_buffer.commit" }
        h.control("stop"); h.audio(["speechEnd": 7000])
        socket.commit(); socket.complete("Everything.")
        try await wait { h.commands("transcribe").count == 1 }
        #expect(h.commands("transcribe").first?["openAITranscript"] == "Everything.")
        #expect(socket.types.filter { $0 == "input_audio_buffer.commit" }.count == 1)
    }

    @Test func rejectedLaterTurnFallsBackOnceForTheEntireRecording() async throws {
        let socket = FixtureSocket(), h = begin(socket, mode: .standard)
        h.pause(h.recordID, ["cutSample": 10000])
        try await wait { socket.types.last == "input_audio_buffer.commit" }
        socket.commit(); socket.complete("First")
        try await wait { h.c.liveText == "First" }
        h.control("stop"); h.audio(["speechEnd": 16000])
        try await wait { socket.types.filter { $0 == "input_audio_buffer.commit" }.count == 2 }
        socket.commit("tail")
        socket.reply(["type": "conversation.item.input_audio_transcription.failed", "item_id": "tail", "error": ["code": "server_error"]])
        try await wait { h.commands("transcribe").count == 1 }
        let request = try #require(h.commands("transcribe").first)
        #expect(request["samples"] == 16000 && request["openAITranscript"] == nil)
        socket.complete("late", id: "tail")
        h.result(h.recordID, "Recovered both phrases.")
        #expect(h.commands("paste").count == 1 && h.commands("paste").first?["text"] == "Recovered both phrases.")
        #expect(h.runs.runs.first?.model == "cohere-transcribe" && h.uploader.uploads.isEmpty)
    }

    @Test func lifecycle() async throws {
        let keys = FixtureKeys(nil)
        let setup = OpenAISetup()
        let c = client(FixtureSocket(), keys: keys)
        var selected = false
        await setup.check(c) { selected = true }
        #expect(setup.editing && !selected)
        setup.editing = false
        #expect(try await keys.readKey() == nil)
        await setup.save(" first  ", client: c) { selected = true }
        #expect(selected && setup.saved && !setup.editing)
        await keys.lock(true)
        await setup.save("second", client: c) { Issue.record("locked save changed selection") }
        await setup.remove(c) { Issue.record("locked remove changed selection") }
        await setup.check(c) { Issue.record("locked read changed selection") }
        #expect(setup.problem == OpenAIError.keychain.message)
        await keys.lock(false)
        #expect(try await keys.readKey() == "first")
        await setup.save("second", client: c) {}
        #expect(try await keys.readKey() == "second")
        await setup.remove(c) { selected = false }
        #expect(!selected && !setup.saved)
        #expect(try await keys.readKey() == nil)
    }

    @Test func connectionTestIsEmptyAndCancellable() async throws {
        let keys = FixtureKeys()
        let first = FixtureSocket(), second = FixtureSocket()
        let setup = OpenAISetup()
        var draftClient = client(first, keys: keys)
        draftClient.connect = { key in
            #expect(key == "draft")
            return first
        }
        setup.test(draftClient, draft: "draft")
        try await wait { first.sent.count == 1 }
        #expect(first.sent == [OpenAIClient.update(english: false, keywords: [])])
        #expect(setup.testResult == nil)
        setup.cancelTest()
        try await wait { first.closed }
        setup.test(client(second, keys: keys))
        first.accept()
        second.accept()
        try await wait { second.closed && setup.passed }
        #expect(setup.testResult == "Connected to OpenAI. Transcription session accepted.")
        #expect(second.sent == first.sent)
        #expect(try await keys.readKey() == "fixture-only")
        setup.cancelTest()
        #expect(setup.testResult == nil)
    }

    @Test func timeoutAndSanitizedErrors() async throws {
        let socket = FixtureSocket()
        var c = client(socket)
        c.setupTimeout = .milliseconds(30)
        do { try await c.test(); Issue.record("test should time out") }
        catch { #expect(error as? OpenAIError == .timeout) }
        #expect(socket.closed)
        for (code, reason) in [("invalid_api_key", OpenAIError.rejected), ("model_not_found", .access),
                               ("insufficient_quota", .quota), ("rate_limit_exceeded", .rate), ("server_error", .service)] {
            let problem = FixtureSocket()
            problem.reply(["type": "error", "error": ["code": .string(code), "message": "fixture-only"]])
            do { try await client(problem).test(); Issue.record("test should fail") }
            catch { #expect(error as? OpenAIError == reason && !reason.message.contains("fixture-only")) }
            #expect(problem.closed)
        }
    }

    @Test func delayedSetupReplayEarlyStopAndFinalBeforeCommitAck() async throws {
        let socket = FixtureSocket(), recording = OpenAIRecording()
        let c = client(socket)
        let task = Task {
            try await c.run(mode: .live, recording: recording, english: true, words: ["Alpha", "alpha", "A>B", "A\nB", "x → y", "Beta"], preview: nil)
        }
        let bytes = [Int16(0), 300, 600, 900, 1200, 1500].withUnsafeBytes { Data($0) }
        recording.append(offset: 0, pcm: bytes.prefix(6))
        recording.append(offset: 0, pcm: bytes.prefix(8))
        recording.stop(samples: 6)
        try await wait { !socket.sent.isEmpty }
        #expect(socket.sent == [OpenAIClient.update(mode: .live, english: true, keywords: ["Alpha", "Beta"])])
        socket.reply(["type": "error", "error": ["param": "session.audio.input.transcription.keywords"]])
        try await wait { socket.sent.count == 2 }
        #expect(socket.sent.last == OpenAIClient.update(mode: .live, english: true, keywords: []))
        socket.accept(.live)
        try await wait { !socket.pcm.isEmpty }
        #expect(!socket.types.contains("input_audio_buffer.commit"))
        recording.append(offset: 4, pcm: bytes.suffix(4))
        recording.stop(samples: 6)
        try await wait { socket.types.last == "input_audio_buffer.commit" }
        let expected: [Int16] = [0, 200, 400, 600, 800, 1000, 1200, 1400, 1500]
        #expect(socket.pcm == expected.withUnsafeBytes { Data($0) })
        socket.delta("discard")
        socket.complete("wrong", id: "another")
        socket.complete("right")
        socket.commit()
        #expect(try await task.value == "right")
        #expect(socket.closed && socket.types.filter { $0 == "input_audio_buffer.commit" }.count == 1)
    }

    private func begin(_ socket: FixtureSocket, mode: OpenAITranscriptionMode = .live, preview: Bool = true, loaded: Bool = true) -> Harness {
        var settings = DictationSettings()
        settings.openAI = true
        settings.openAIMode = mode
        settings.streamText = preview
        let h = Harness(settings: settings)
        h.c.openAIClient = client(socket)
        h.words.global = ["Global"]
        h.words.byApp = ["mail": ["Scoped"], "other": ["Excluded"]]
        if loaded { h.loaded() }
        h.control("start", paste: true)
        h.emit("recording", ["navigationContext": ["appId": "mail", "appName": "Mail", "pageTitle": "private"]])
        h.emit("feedback", ["state": "recording"])
        if mode == .live { h.pause(h.recordID) }
        h.c.pending?.remote?.append(offset: 0, pcm: Data(repeating: 3, count: 32000))
        socket.accept(mode)
        return h
    }

    @Test(arguments: [true, false]) func previewAndDelivery(_ preview: Bool) async throws {
        let socket = FixtureSocket()
        let h = begin(socket, preview: preview)
        try await wait { !socket.pcm.isEmpty }
        let update = OpenAIClient.update(mode: .live, english: false, keywords: ["Scoped", "Global"])
        #expect(socket.sent.first == update)
        #expect(h.commands("preparePause").isEmpty && h.commands("prepareSpeech").isEmpty)
        socket.delta("draft")
        if preview { try await wait { h.c.overlay.text == "draft" } }
        else { await h.settle(); #expect(h.c.liveText.isEmpty && h.c.overlay.text.isEmpty) }
        h.words.global = ["Changed"]
        h.control("stop"); h.audio(["speechEnd": 14000])
        try await wait { socket.types.last == "input_audio_buffer.commit" }
        socket.commit()
        socket.complete("final only")
        try await wait { h.commands("transcribe").count == 1 }
        let request = try #require(h.commands("transcribe").first)
        #expect(request["openAITranscript"] == "final only" && request["pauseTranscription"] == false)
        #expect(request["dictionary"] == ["Scoped", "Global"])
        #expect(!(try request.encodedLine()).contains("fixture-only"))
        h.c.settings.openAI = false
        h.c.settings.server = .init(enabled: true, address: "example.test", token: "other", platform: "https://example.test", signedIn: true)
        h.result(h.recordID, "Final only.")
        h.result(h.recordID, "duplicate")
        #expect(h.commands("paste").count == 1 && h.commands("paste").first?["text"] == "Final only.")
        #expect(h.runs.runs.first?.model == "gpt-live-transcribe" && h.uploader.uploads.isEmpty)
    }

    @Test func disconnectAndSwitch() async throws {
        for disconnect in [true, false] {
            let socket = FixtureSocket(), h = begin(socket)
            socket.delta("discard")
            try await wait { h.c.liveText == "discard" }
            if disconnect { socket.close() } else { h.c.settings.openAI = false }
            try await wait { h.c.liveText.isEmpty && h.c.overlay.text.isEmpty }
            h.control("stop"); h.audio()
            #expect(h.commands("transcribe").count == 1 && h.commands("transcribe").first?["openAITranscript"] == nil)
            socket.complete("late")
            h.result(h.recordID, "Mac")
            #expect(h.commands("paste").count == 1 && h.c.openAINotice != nil)
            #expect(h.runs.runs.first?.server?["fallback"]?.string != nil)
        }
    }

    @Test func silenceCancelAndUnavailableFallback() async throws {
        for action in ["silence", "cancel", "timeout"] {
            let socket = FixtureSocket(), h = begin(socket, loaded: false)
            try await wait { !socket.pcm.isEmpty }
            if action == "cancel" { h.c.cancel() }
            else {
                h.control("stop"); h.audio(["speechEnd": action == "silence" ? 0 : 15000])
                if action == "timeout" { h.clock.advance(21); #expect(h.c.error.contains("Transcriptions")) }
            }
            try await wait { socket.closed }
            socket.complete("late")
            #expect(h.commands("transcribe").isEmpty && h.commands("paste").isEmpty)
        }
    }

    @Test func overlappingCallerSessions() async throws {
        let first = FixtureSocket(), second = FixtureSocket()
        let h = Harness()
        h.c.settings.openAI = true
        for (socket, name) in [(first, "one"), (second, "two")] {
            h.c.openAIClient = client(socket)
            _ = h.c.startSession(name)
            let id = h.recordID
            h.emit("recording", ["requestId": .string(id)])
            h.c.pending?.remote?.append(offset: 0, pcm: Data(repeating: 3, count: 32000))
            h.c.stopSession(name) { h.replies[name] = $0 }
            h.audio(["requestId": .string(id)])
            socket.accept()
        }
        try await wait { [first, second].allSatisfy { $0.types.last == "input_audio_buffer.commit" } }
        second.commit(); second.complete("two")
        first.commit(); first.complete("one")
        try await wait { h.replies["one"] != nil && h.replies["two"] != nil }
        #expect(h.replies["one"]?.text == "1")
        #expect(h.replies["two"]?.text == "2")
        #expect(h.commands("paste").isEmpty && h.uploader.uploads.isEmpty && h.runs.runs.count == 2)
    }

    @Test func longRecordingThroughRelay() async throws {
        let socket = FixtureSocket(), relay = OpenAIAudio()
        let input = relay.start("a")
        let c = client(socket)
        let task = Task { try await c.run(recording: input, english: false, words: [], preview: nil) }
        socket.accept()
        let count = 16_000 * 65
        for offset in stride(from: 0, to: count, by: 8000) {
            var frame: [UInt8] = [1, 1, 97]
            for value in [UInt32(offset), UInt32(8000)] { withUnsafeBytes(of: value.littleEndian) { frame += $0 } }
            frame += Array(repeating: UInt8(1), count: 16000)
            relay.receive(frame)
            relay.receive(frame)
        }
        input.stop(samples: count)
        try await wait { socket.types.last == "input_audio_buffer.commit" }
        socket.commit()
        socket.complete("Synthetic long recording.")
        #expect(try await task.value == "Synthetic long recording.")
        #expect(socket.pcm.count == 65 * 24000 * 2)
        relay.remove("a")
    }

    @Test func missingOrRevokedKeyAndLocalRecovery() async throws {
        for missing in [true, false] {
            let socket = FixtureSocket()
            let h = Harness()
            h.loaded()
            h.c.settings.openAI = true
            h.c.openAIClient = client(socket, keys: FixtureKeys(missing ? nil : "fixture-only"))
            h.control("start")
            h.emit("recording")
            if !missing { socket.reply(["type": "error", "error": ["code": "invalid_api_key", "message": "fixture-only"]]) }
            try await wait { h.c.openAINotice != nil }
            h.control("stop"); h.audio()
            #expect(h.commands("transcribe").count == 1)
            #expect(!h.c.openAINotice!.contains("fixture-only"))
            #expect(h.c.openAINotice!.contains(missing ? "Add" : "Replace"))
            #expect(socket.pcm.isEmpty)
            h.result(h.recordID, "Recovered")
            #expect(h.runs.runs.first?.model == "cohere-transcribe" && h.uploader.uploads.isEmpty)
        }
    }

    @Test func matchingFinalSurvivesOptionalCleanupFailure() async throws {
        let socket = FixtureSocket(), h = begin(socket)
        h.control("stop"); h.audio()
        try await wait { socket.types.last == "input_audio_buffer.commit" }
        socket.commit(); socket.complete("Accepted")
        try await wait { h.commands("transcribe").count == 1 }
        h.emit("error", ["requestId": .string(h.recordID), "message": "Cleanup failed"], .speech)
        h.result(h.recordID, "late")
        #expect(h.commands("paste").count == 1 && h.commands("paste").first?["text"] == "Accepted")
        #expect(h.runs.runs.first?.model == "gpt-live-transcribe")
    }

    @Test func selfHostedCannotAdoptLocalOrRevokedRecordings() {
        for startAuthorized in [true, false] {
            let h = Harness()
            let server = DictationServerSettings(enabled: true, address: "example.test", token: "fixture",
                                                 platform: "https://example.test", signedIn: true)
            if startAuthorized { h.c.settings.server = server }
            h.loaded(); h.control("start"); h.emit("recording")
            #expect((h.commands("prepareSpeech").first?["allowServer"]?.bool == true) == startAuthorized)
            h.c.settings.server.enabled = false
            h.c.settings.server = server
            h.control("stop"); h.audio()
            h.result(h.recordID, "Keep local.")
            #expect(h.uploader.uploads.isEmpty)
        }
    }

    @Test func commandsAndDisabledDictionary() async throws {
        let socket = FixtureSocket()
        var settings = DictationSettings()
        settings.openAI = true
        settings.dictionaryEnabled = false
        let h = Harness(settings: settings, router: true)
        h.words.global = ["Excluded"]
        h.c.openAIClient = client(socket)
        h.loaded(); h.gesture(.command); h.emit("recording")
        #expect(h.c.pending?.remote == nil && h.commands("prepareSpeech").count == 1)
        h.c.cancel()
        h.control("start"); h.emit("recording")
        try await wait { !socket.sent.isEmpty }
        #expect(socket.sent == [OpenAIClient.update(english: false, keywords: [])])
        h.c.cancel()
        try await wait { socket.closed }
    }
}
