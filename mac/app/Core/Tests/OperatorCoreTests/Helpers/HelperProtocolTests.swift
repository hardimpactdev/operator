import Foundation
import Testing
@testable import OperatorCore

@Suite("Helper protocol")
struct HelperProtocolTests {
    @Test func framerSplitsChunksIntoLines() {
        var framer = HelperLineFramer()
        #expect(framer.append(Array("{\"type\":\"on".utf8)).isEmpty)
        #expect(framer.append(Array("line\"}\n{\"a\":1}\r\n\n{\"b\"".utf8)) == ["{\"type\":\"online\"}", "{\"a\":1}"])
        #expect(framer.finish() == "{\"b\"")
        #expect(framer.finish() == nil)
    }

    @Test func framerDropsOverlongLinesWhole() {
        var framer = HelperLineFramer(limit: 8)
        #expect(framer.append(Array("0123456789abcdef\nok\n".utf8)) == ["ok"])
    }

    @Test func eventsParseWithEngineAndKeepNestedFields() throws {
        let line = #"{"type":"recording","requestId":"r1","navigationContext":{"appId":"com.apple.Safari","browser":true},"inputDevice":{"name":"MacBook Pro Microphone","bluetooth":false}}"#
        let event = try HelperEvent(line: line, engine: .native)
        #expect(event.kind == .recording)
        #expect(event.engine == .native)
        #expect(event.requestId == "r1")
        #expect(event.navigationContext?["appId"]?.string == "com.apple.Safari")
        #expect(event.fields["type"] == nil)
        let again = try HelperEvent(line: try event.encodedLine(), engine: .speech)
        #expect(again.fields == event.fields)
    }

    @Test func eventsRejectNonObjects() {
        #expect(throws: (any Error).self) { try HelperEvent(line: "[1]", engine: .native) }
        #expect(throws: (any Error).self) { try HelperEvent(line: #"{"no":"type"}"#, engine: .native) }
        #expect(throws: (any Error).self) { try HelperEvent(line: "not json", engine: .native) }
    }

    @Test func numericAccessors() throws {
        let event = try HelperEvent(line: #"{"type":"audio","samples":16000,"speechEnd":81920.0,"duration":1.25,"cutSample":1.5}"#, engine: .native)
        #expect(event.samples == 16000)
        #expect(event.speechEnd == 81920)
        #expect(event.duration == 1.25)
        #expect(event.cutSample == nil)
        #expect(HelperEvent("unknownThing").kind == .unknown)
    }

    @Test func nativeRequestsEncodeFlatAndRoundTrip() throws {
        let record = NativeRequest.record(.init(sounds: true, microphone: "", screenContext: false, pauseTranscription: true, requestId: "r1"))
        let line = try HelperLine.encode(record)
        #expect(line == #"{"action":"record","microphone":"","pauseTranscription":true,"requestId":"r1","screenContext":false,"sounds":true}"#)
        #expect(try JSONDecoder().decode(NativeRequest.self, from: Data(line.utf8)) == record)
        #expect(try HelperLine.encode(NativeRequest.stop) == #"{"action":"stop"}"#)
        #expect(try HelperLine.encode(NativeRequest.cancel(.init(reason: "escape"))) == #"{"action":"cancel","reason":"escape"}"#)
        #expect(try HelperLine.encode(NativeRequest.feedback(.init(state: .arming))) == #"{"action":"feedback","state":"arming"}"#)
        #expect(try HelperLine.encode(NativeRequest.paste(.init(text: "Ship it\nnow", requestId: "r", submit: true)))
                == #"{"action":"paste","requestId":"r","submit":true,"text":"Ship it\nnow"}"#)
    }

    @Test func speechRequestsEncodeLikeTheReactApp() throws {
        let load = SpeechRequest.load(.init(model: "cohere-transcribe", detector: "whisper", server: ServerCommand()))
        #expect(try HelperLine.encode(load)
                == #"{"action":"load","detector":"whisper","model":"cohere-transcribe","server":{"address":"","enabled":false,"token":""}}"#)
        let metal = SpeechRequest.load(.init(model: "cohere-transcribe", detector: "none", server: ServerCommand(), cohereBackend: "metal"))
        #expect(try HelperLine.encode(metal).contains(#""cohereBackend":"metal""#))
        #expect(try JSONDecoder().decode(SpeechRequest.self, from: Data(HelperLine.encode(metal).utf8)) == metal)
        let cleanup = SpeechRequest.loadCleanup(.init(model: "gemma4-e4b", decisionContext: true, rewrite: true))
        #expect(try !HelperLine.encode(cleanup).contains("cleanupBackend"))
        let metalCleanup = SpeechRequest.loadCleanup(.init(model: "gemma4-e4b", decisionContext: true, rewrite: true, cleanupBackend: "metal"))
        #expect(try HelperLine.encode(metalCleanup).contains(#""cleanupBackend":"metal""#))
        #expect(try JSONDecoder().decode(SpeechRequest.self, from: Data(HelperLine.encode(metalCleanup).utf8)) == metalCleanup)
        let transcribe = SpeechRequest.transcribe(.init(model: "cohere-transcribe", samples: 16000, language: "auto", requestId: "r", context: "",
                                                        pauseTranscription: true, termFix: true, speechEnd: 81920, dictionary: ["Qwen"]))
        let line = try HelperLine.encode(transcribe)
        #expect(!line.contains("postProcessing") && !line.contains("app"))
        #expect(line.contains(#""samples":16000"#) && line.contains(#""speechEnd":81920"#))
        #expect(try JSONDecoder().decode(SpeechRequest.self, from: Data(line.utf8)) == transcribe)
        // Tail preparation: the stop's request under its own action, so only the action differs.
        let tail = SpeechRequest.prepareTail(.init(model: "cohere-transcribe", samples: 16000, language: "auto", requestId: "r", context: "",
                                                   pauseTranscription: true, termFix: true, speechEnd: 81920, dictionary: ["Qwen"]))
        let tailLine = try HelperLine.encode(tail)
        #expect(tailLine == line.replacingOccurrences(of: #""action":"transcribe""#, with: #""action":"prepareTail""#))
        #expect(try JSONDecoder().decode(SpeechRequest.self, from: Data(tailLine.utf8)) == tail)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(SpeechRequest.self, from: Data(#"{"action":"nope"}"#.utf8)) }
    }

    @Test func helperJSONLiteralsAndLines() throws {
        let value: HelperJSON = ["a": [1, "two", true, nil], "b": 2.5]
        #expect(try value.encodedLine() == #"{"a":[1,"two",true,null],"b":2.5}"#)
        #expect(try HelperJSON.parse(value.encodedLine()) == value)
        #expect(value["a"]?.array?[1].string == "two")
    }
}

@Suite("Helper restart policy")
struct HelperRestartPolicyTests {
    @Test func threeRestartsWithBackoffThenGiveUp() {
        var slot = HelperRestartPolicy()
        #expect(slot.exited(at: 0) == .restart(after: 0.5))
        #expect(slot.restarting)
        #expect(slot.exited(at: 1) == .restart(after: 2))
        #expect(slot.exited(at: 4) == .restart(after: 5))
        #expect(slot.exited(at: 10) == .giveUp)
        #expect(slot.failed && !slot.restarting)
        slot.reset()
        #expect(!slot.failed)
        #expect(slot.exited(at: 11) == .restart(after: 0.5))
    }

    @Test func stopsOlderThanAMinuteAreForgotten() {
        var slot = HelperRestartPolicy()
        for second in 0..<3 { _ = slot.exited(at: Double(second)) }
        #expect(slot.exited(at: 70) == .restart(after: 0.5))
        #expect(slot.exited(at: 71) == .restart(after: 2))
    }

    @Test func failureMessageNamesTheHelper() {
        #expect(HelperRestartPolicy.failureMessage(.native).hasPrefix("The audio helper"))
        #expect(HelperRestartPolicy.failureMessage(.speech) == "The speech engine stopped 4 times within a minute. Click Retry to start it again.")
    }
}
