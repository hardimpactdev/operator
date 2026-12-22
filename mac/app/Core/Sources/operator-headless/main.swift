import AVFoundation
import Foundation
import OperatorCore
import OperatorPlatform

// operator-headless: one dictation through the real helpers and the DictationCoordinator, no UI.
//
//   operator-headless --resources <folder> --data <scratch folder> --audio <wav> [options]
//
// <folder> is an app bundle's Contents/Resources, or a directory of bare development helpers. operator-native records the WAV instead of the microphone
// (OPERATOR_TEST_AUDIO, as the Tauri app is tested), the coordinator starts a recording as the Local
// API does (no paste), stops it after the audio, and the run is printed as JSON on stdout.
// Diagnostics go to stderr. Use a scratch data folder: HOME and CFFIXED_USER_HOME point inside it.
//
// Options:
//   --speech-resources <dir>  word lists and rules (default <folder>/speech; a checkout: mac/whisper/Resources)
//   --models <dir>            link <data>/models to existing models instead of downloading them
//   --cleanup                 also load Qwen3.5 4B (Dictionary decisions); off by default
//   --cleanup-model <key>     none or qwen35-4b
//   --language <code>         auto (default) or en
//   --no-voice-commands       do not keep Whisper for command matching
//   --cohere-metal            Cohere Transcribe 2 and Gemma 4 E4B on the worker's Metal engines (opt-in; default MLX)
//   --dictionary-only        disable sentence rewrite
//   --no-unit-symbols        keep full unit spellings (symbols are on by default)
//   --no-spoken-punctuation  keep spoken marks as words ("base colon 5"; on by default)
//   --words a,b,c             Dictionary words
//   --tail <seconds>          stop this long after the audio's end (default 0.8)
//   --timeout <seconds>       give up after this long in total (default 900)
//   --model-base-url <url>    the model download server (default Operator's)
//   --verbose                 print helper log lines and state changes on stderr

struct Options {
    var resources: URL?
    var speechResources: URL?
    var data: URL?
    var audio: URL?
    var models: URL?
    var cleanupModel = "none"
    var language = "auto"
    var voiceCommands = true
    var cohereMetal = false
    var rewrite = true
    var abbreviateUnits = true
    var spokenPunctuation = true
    var words: [String] = []
    var tail = 0.8
    var timeout = 900.0
    var modelBaseURL = HelperConfiguration.defaultModelBaseURL
    var verbose = false

    static let usage = "usage: operator-headless --resources <folder> --data <scratch folder> --audio <wav> [--speech-resources <dir>] [--models <dir>] [--cleanup | --cleanup-model none|qwen35-4b] [--language auto|en] [--no-voice-commands] [--cohere-metal] [--dictionary-only] [--no-unit-symbols] [--no-spoken-punctuation] [--words a,b] [--tail s] [--timeout s] [--model-base-url url] [--verbose]"

    init(_ arguments: [String]) throws {
        var rest = arguments[...]
        func value(_ name: String) throws -> String {
            guard let next = rest.popFirst() else { throw HelperChannelError("\(name) needs a value.\n\(Self.usage)") }
            return next
        }
        func path(_ name: String) throws -> URL { URL(fileURLWithPath: try value(name)).standardizedFileURL }
        while let argument = rest.popFirst() {
            switch argument {
            case "--resources": resources = try path(argument)
            case "--speech-resources": speechResources = try path(argument)
            case "--data": data = try path(argument)
            case "--audio": audio = try path(argument)
            case "--models": models = try path(argument)
            case "--cleanup": cleanupModel = "qwen35-4b"
            case "--cleanup-model":
                cleanupModel = try value(argument)
                guard ["none", "qwen35-4b"].contains(cleanupModel) else { throw HelperChannelError("Unknown cleanup model") }
            case "--language":
                language = try value(argument)
                guard ["auto", "en"].contains(language) else { throw HelperChannelError("Language must be auto or en") }
            case "--no-voice-commands": voiceCommands = false
            case "--cohere-metal": cohereMetal = true
            case "--dictionary-only": rewrite = false
            case "--no-unit-symbols": abbreviateUnits = false
            case "--no-spoken-punctuation": spokenPunctuation = false
            case "--words": words = try value(argument).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            case "--tail": tail = Double(try value(argument)) ?? tail
            case "--timeout": timeout = Double(try value(argument)) ?? timeout
            case "--model-base-url": modelBaseURL = try value(argument)
            case "--verbose": verbose = true
            case "-h", "--help": throw HelperChannelError(Self.usage)
            default: throw HelperChannelError("Unknown argument \(argument).\n\(Self.usage)")
            }
        }
        guard resources != nil, data != nil, audio != nil else { throw HelperChannelError(Self.usage) }
    }
}

func note(_ text: String) { FileHandle.standardError.write(Data("operator-headless: \(text)\n".utf8)) }

/// ⌘V is never sent: the recording is started without paste.
@MainActor
final class NoKeys: PasteKeySending {
    func sendPaste() throws { throw HelperChannelError("operator-headless does not paste.") }
    func sendReturn() throws {}
}

@MainActor
final class Runs: DictationRunSink {
    var saved: [DictationRunRecord] = []
    let store: StateStore
    let archive: TranscriptArchive?
    var error: Error?
    init(folder: URL) {
        store = StateStore(folder: folder)
        do { archive = try TranscriptArchive(stateFolder: folder) }
        catch { archive = nil; self.error = error }
    }
    func recordEvidence(_ evidence: HelperJSON, forRun id: String) {
        do { try archive?.append(.init(id: evidence["id"]?.string ?? UUID().uuidString, fields: evidence.stored), run: id) }
        catch { self.error = error }
    }
    func recordingSaveFailed(_ message: String) { error = ArchiveError(message) }
    func beginReview(_ record: DictationRunRecord) {
        do { try archive?.begin(Run(record)) } catch { self.error = error }
    }
    func interruptReview(forRun id: String, reason: String) {
        do { try archive?.interrupt(id, reason: reason) } catch { self.error = error }
    }
    func discardReview(forRun id: String) {
        do { try archive?.delete(id) } catch { self.error = error }
    }
    func save(_ run: DictationRunRecord) {
        saved.insert(run, at: 0)
        do { try archive?.save(Run(run)); try store.save(runs: saved.map(Run.init)) } catch { self.error = error }
    }
    func setDelivery(_ delivery: DictationDelivery, forRun id: String) {}
    var previousLanguage: String? { nil }
}

@MainActor
final class StatusLog: DictationStatusSink {
    let verbose: Bool
    var last: DictationStatus?
    init(verbose: Bool) { self.verbose = verbose }
    func publish(_ status: DictationStatus) {
        if verbose, status.status != last?.status || status.loaded != last?.loaded || status.error != last?.error {
            note("status \(status.status.rawValue), loaded \(status.loaded ?? "none")\(status.error.map { ", error: \($0)" } ?? "")")
        }
        last = status
    }
    func publish(_ activation: DictationActivation) {}
}

extension DictationRunRecord {
    var json: HelperJSON {
        var object: [String: HelperJSON] = [
            "id": .string(id), "mode": .string(mode.rawValue), "model": .string(model), "text": .string(text),
            "seconds": .number(seconds), "duration": .number(duration), "language": .string(language), "created": .string(created),
        ]
        if let cleanup { object["cleanup"] = cleanup }
        if let termFix { object["termFix"] = termFix }
        if let route { object["route"] = route }
        if let server { object["server"] = server }
        if let appId { object["appId"] = .string(appId) }
        if let appName { object["appName"] = .string(appName) }
        if let place { object["place"] = .string(place) }
        if let delivery { object["delivery"] = .string(delivery.rawValue) }
        return .object(object)
    }
}

@MainActor
func runHeadless(_ options: Options) async -> Int32 {
    let fileManager = FileManager.default
    let data = options.data!
    let audio = options.audio!
    guard fileManager.fileExists(atPath: audio.path) else { note("No audio file at \(audio.path)."); return 2 }
    let seconds: Double
    do {
        let file = try AVAudioFile(forReading: audio)
        seconds = Double(file.length) / file.processingFormat.sampleRate
    } catch { note("Cannot read \(audio.path): \(error.localizedDescription)"); return 2 }
    let home = data.appendingPathComponent("home")
    do {
        try fileManager.createDirectory(at: home, withIntermediateDirectories: true)
        if let models = options.models {
            let link = data.appendingPathComponent("models")
            if (try? fileManager.destinationOfSymbolicLink(atPath: link.path)) == nil && !fileManager.fileExists(atPath: link.path) {
                try fileManager.createSymbolicLink(at: link, withDestinationURL: models)
            }
        }
    } catch { note("Cannot prepare \(data.path): \(error.localizedDescription)"); return 2 }

    var environment = ProcessInfo.processInfo.environment
    environment["OPERATOR_TEST_AUDIO"] = audio.path
    environment["HOME"] = home.path
    environment["CFFIXED_USER_HOME"] = home.path
    var configuration = HelperConfiguration(resources: options.resources!, dataFolder: data, modelBaseURL: options.modelBaseURL, environment: environment)
    // Development helpers are bare executables; shipping apps always use the nested bundles.
    if fileManager.isExecutableFile(atPath: options.resources!.appendingPathComponent("operator-native").path) {
        configuration.nativeExecutable = options.resources!.appendingPathComponent("operator-native")
        configuration.speechExecutable = options.resources!.appendingPathComponent("operator-stt")
    }
    if let speech = options.speechResources { configuration.speechResources = speech }
    let supervisor = HelperSupervisor(configuration: configuration)

    var settings = DictationSettings()
    settings.recordingSounds = false
    settings.postProcessing = options.cleanupModel
    settings.language = options.language
    settings.voiceCommands = options.voiceCommands
    settings.cohereMetal = options.cohereMetal
    settings.rewrite = options.rewrite
    settings.abbreviateUnits = options.abbreviateUnits
    settings.spokenPunctuation = options.spokenPunctuation
    let runs = Runs(folder: data.appendingPathComponent("state"))
    let coordinator = DictationCoordinator(channel: supervisor, keys: NoKeys(), runs: runs, words: StaticWordSource(global: options.words),
                                           statusSink: StatusLog(verbose: options.verbose), settings: settings)
    let verbose = options.verbose
    let pump = Task { @MainActor in
        for await event in supervisor.events {
            if verbose, event.kind == .log, let message = event.message { note("\(event.engine.rawValue): \(message)") }
            if event.kind == .progress || event.kind == .cleanupProgress, let message = event.message {
                note("\(message)\(event.percent.map { String(format: " %.0f%%", $0) } ?? "")")
            }
            coordinator.handle(event)
        }
    }
    defer { pump.cancel(); supervisor.shutdown() }

    note("audio \(audio.lastPathComponent): \(String(format: "%.1f", seconds)) s; data \(data.path)")
    let started = Date()
    coordinator.launch()
    let answer = coordinator.control(.start, paste: false)
    guard answer.code == 202 else { note("Could not start: \(answer.body)"); return 1 }
    var recordingSince: Date?
    var stoppedAt: Date?
    var message = ""
    while Date().timeIntervalSince(started) < options.timeout {
        try? await Task.sleep(for: .milliseconds(50))
        if coordinator.message != message {
            message = coordinator.message
            if verbose { note("“\(message)”") }
        }
        if recordingSince == nil, coordinator.status == .recording { recordingSince = Date() }
        if let since = recordingSince, stoppedAt == nil, Date().timeIntervalSince(since) >= seconds + options.tail {
            _ = coordinator.control(.stop)
            stoppedAt = Date()
            note("stopped after \(String(format: "%.1f", Date().timeIntervalSince(since))) s of recording")
        }
        if let stoppedAt, let run = runs.saved.first {
            if let error = runs.error { note("Cannot persist run: \(error)"); return 1 }
            var object = run.json.object ?? [:]
            object["stopToText"] = .number((Date().timeIntervalSince(stoppedAt) * 100).rounded() / 100)
            print((try? HelperJSON.object(object).encodedLine()) ?? "{}")
            return 0
        }
        if stoppedAt != nil, coordinator.status == .ready || coordinator.status == .idle, !coordinator.hasActiveRecording {
            let failure: HelperJSON = ["error": .string(coordinator.error.isEmpty ? coordinator.message : coordinator.error)]
            print((try? failure.encodedLine()) ?? "{}")
            return 1
        }
        if stoppedAt == nil, recordingSince == nil, !coordinator.error.isEmpty, coordinator.status == .idle || coordinator.status == .ready {
            note("failed before recording: \(coordinator.error)")
            return 1
        }
    }
    note("timed out after \(Int(options.timeout)) s (status \(coordinator.status.rawValue): \(coordinator.message))")
    return 3
}

let options: Options
do { options = try Options(Array(CommandLine.arguments.dropFirst())) } catch {
    note("\(error)")
    exit(2)
}
// A helper that exits must not end this process on a write to its closed pipe.
signal(SIGPIPE, SIG_IGN)
exit(await runHeadless(options))
