import Darwin
import Foundation
import OperatorCore
import Synchronization

/// Helpers have their own bundles under Contents/Helpers. Resources/speech holds word lists,
/// cleanup rules and models.json. Both helpers get the app data folder as their argument; the speech worker also
/// gets `OPERATOR_SPEECH_RESOURCES` and `OPERATOR_MODEL_BASE_URL` (as main.rs `launch` passed them).
public struct HelperConfiguration: Sendable {
    /// Operator's model download server (src-tauri/model-base-url.txt); empty means Hugging Face only.
    public static let defaultModelBaseURL = ProductIdentity.modelBaseURL

    public var nativeExecutable: URL
    public var speechExecutable: URL
    public var speechResources: URL
    public var dataFolder: URL
    public var modelBaseURL: String
    /// The environment both helpers start from (main.rs inherited Operator's own). Set
    /// `OPERATOR_TEST_AUDIO` here to record a file instead of the microphone.
    public var environment: [String: String]
    /// Restart delays after unexpected stops; one more stop within a minute gives up.
    public var backoff: [Double]

    public init(nativeExecutable: URL, speechExecutable: URL, speechResources: URL, dataFolder: URL,
                modelBaseURL: String = HelperConfiguration.defaultModelBaseURL,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                backoff: [Double] = HelperRestartPolicy.backoff) {
        self.nativeExecutable = nativeExecutable; self.speechExecutable = speechExecutable; self.speechResources = speechResources
        self.dataFolder = dataFolder; self.modelBaseURL = modelBaseURL; self.environment = environment; self.backoff = backoff
    }

    /// Launch the nested executables directly, preserving the parent's TCC responsibility.
    public init(resources: URL, dataFolder: URL, modelBaseURL: String = HelperConfiguration.defaultModelBaseURL,
                environment: [String: String] = ProcessInfo.processInfo.environment) {
        let helpers = resources.deletingLastPathComponent().appendingPathComponent("Helpers")
        self.init(nativeExecutable: helpers.appendingPathComponent("OperatorNative.app/Contents/MacOS/operator-native"),
                  speechExecutable: helpers.appendingPathComponent("OperatorSTT.app/Contents/MacOS/operator-stt"),
                  speechResources: resources.appendingPathComponent("speech"),
                  dataFolder: dataFolder, modelBaseURL: modelBaseURL, environment: environment)
    }

    public func launch(_ engine: HelperEngine, fd3: Int32?) -> HelperProcess.Launch {
        switch engine {
        case .native:
            return .init(executable: nativeExecutable, arguments: [dataFolder.path], environment: environment, fd3: fd3)
        case .speech:
            // The download server is fixed by the build; an inherited value never replaces it.
            var environment = environment
            environment["OPERATOR_SPEECH_RESOURCES"] = speechResources.path
            environment["OPERATOR_MODEL_BASE_URL"] = modelBaseURL
            return .init(executable: speechExecutable, arguments: [dataFolder.path], environment: environment, fd3: fd3)
        }
    }
}

/// Runs and supervises the two helpers (port of main.rs `launch`, `send`, `restart`,
/// `retry_worker`, `unexpected_exit`, `respawn` and supervisor.rs). A helper starts on its first
/// request. When one stops on its own it emits `exited` (`restarting`) and starts it again after
/// 0.5, 2 and 5 s, then `restarted`; a fourth stop within 60 s gives up with `workerFailed` until
/// `retry`. A request during the backoff starts the helper at once. Stderr lines go to
/// helpers.log and out as `log` events. A new speech worker gets a new audio pipe, and operator-native
/// is asked to `replayAudio`; a new operator-native gets a new pipe and relay thread.
@MainActor
public final class HelperSupervisor: HelperChannel {
    public let configuration: HelperConfiguration
    /// Every helper event, in order per helper, plus `exited`, `restarted`, `workerFailed`, `log`.
    public nonisolated let events: AsyncStream<HelperEvent>
    private nonisolated let continuation: AsyncStream<HelperEvent>.Continuation
    private var processes: [HelperEngine: HelperProcess] = [:] {
        didSet { runningNative.withLock { $0 = processes[.native] } }
    }
    /// operator-native, for `writeToRunningNative` from the keyboard thread.
    private nonisolated let runningNative = Mutex<HelperProcess?>(nil)
    private var policies: [HelperEngine: HelperRestartPolicy]
    private var stopping = false
    private let relay = AudioRelay()
    public var openAIAudio: OpenAIAudio { relay.openAIAudio }
    private let log: HelperLog

    public init(configuration: HelperConfiguration) {
        self.configuration = configuration
        (events, continuation) = AsyncStream.makeStream(of: HelperEvent.self)
        policies = Dictionary(uniqueKeysWithValues: HelperEngine.allCases.map { ($0, HelperRestartPolicy(backoff: configuration.backoff)) })
        log = HelperLog(directory: configuration.dataFolder)
    }

    public func isRunning(_ engine: HelperEngine) -> Bool { processes[engine]?.isRunning == true }
    public func pid(_ engine: HelperEngine) -> pid_t? { processes[engine].flatMap { $0.isRunning ? $0.pid : nil } }
    public func hasFailed(_ engine: HelperEngine) -> Bool { policies[engine]?.failed == true }

    // MARK: HelperChannel

    public func send(_ engine: HelperEngine, line: String) throws {
        guard !stopping else { throw HelperChannelError("Operator is quitting.") }
        if !isRunning(engine) {
            // After the supervisor gave up, only Retry starts the helper again. During its backoff a
            // request starts it at once (the scheduled restart then finds it running).
            if hasFailed(engine) { throw HelperChannelError(failureMessage(engine)) }
            try startWorker(engine)
        }
        guard let process = processes[engine] else { throw HelperChannelError("The helper is not running. Try again.") }
        try process.write(line: line)
    }

    /// The hotkey fast path: writes one line to operator-native from any thread, without waiting for
    /// the main actor. Only when it runs; false otherwise (send it with `send` instead).
    public nonisolated func writeToRunningNative(line: String) -> Bool {
        guard let process = runningNative.withLock({ $0 }), process.isRunning else { return false }
        do { try process.write(line: line); return true } catch { return false }
    }

    public func restart(_ engine: HelperEngine) {
        processes.removeValue(forKey: engine)?.terminate()
    }

    public func retry(_ engine: HelperEngine) throws {
        guard !stopping else { throw HelperChannelError("Operator is quitting.") }
        policies[engine]?.reset()
        if !isRunning(engine) { try startWorker(engine) }
        emit(HelperEvent("restarted", engine: engine))
    }

    /// Stops both helpers quietly (Operator quits).
    public func shutdown() {
        stopping = true
        for engine in HelperEngine.allCases { restart(engine) }
        relay.stop()
        continuation.finish()
    }

    /// Both helpers stop together, off the main actor. Remove them before awaiting so neither
    /// delayed restart tasks nor the keyboard fast path can launch new work during termination.
    public func shutdownGracefully() async {
        stopping = true
        let children = Array(processes.values)
        processes.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for child in children { group.addTask { child.stop() } }
        }
        relay.stop()
        continuation.finish()
    }

    // MARK: Processes

    private func failureMessage(_ engine: HelperEngine) -> String {
        HelperRestartPolicy.failureMessage(engine, stops: configuration.backoff.count + 1)
    }

    private nonisolated func emit(_ event: HelperEvent) { continuation.yield(event) }

    private func startWorker(_ engine: HelperEngine) throws {
        processes[engine] = try launch(engine)
        // A new speech worker has no audio yet: operator-native sends the recordings it keeps again.
        if engine == .speech, let native = processes[.native], native.isRunning,
           let line = try? HelperLine.encode(NativeRequest.replayAudio) {
            try? native.write(line: line)
        }
    }

    private func launch(_ engine: HelperEngine) throws -> HelperProcess {
        let product = "Operator"
        let what = engine == .native ? "audio helper" : "speech engine"
        do { try FileManager.default.createDirectory(at: configuration.dataFolder, withIntermediateDirectories: true) }
        catch { throw HelperChannelError("\(product) could not create its data folder (\(error.localizedDescription)).") }
        let audio = try HelperProcess.pipe()
        let log = self.log
        let continuation = self.continuation
        let process: HelperProcess
        do {
            process = try HelperProcess(configuration.launch(engine, fd3: engine == .native ? audio.write : audio.read),
                onLine: { line in
                    guard let event = try? HelperEvent(line: line, engine: engine) else { return }
                    continuation.yield(event)
                },
                onErrorLine: { line in
                    log.append(engine.rawValue, line)
                    continuation.yield(HelperEvent("log", engine: engine, ["message": .string(line)]))
                },
                onExit: { [weak self] _ in
                    Task { @MainActor in self?.unexpectedExit(engine) }
                })
        } catch {
            close(audio.read); close(audio.write)
            throw HelperChannelError("\(product) could not start its \(what) (\(error)). Reinstall \(product).")
        }
        // Keep only this side's end of the audio pipe.
        if engine == .native {
            close(audio.write)
            relay.relay(from: audio.read) { message in
                continuation.yield(HelperEvent("log", engine: .native, ["message": .string(message)]))
            }
        } else {
            close(audio.read)
            relay.attachSpeechWorker(audio.write)
        }
        return process
    }

    /// A helper stopped on its own (or could not start again): restart it after a backoff, or give up.
    private func unexpectedExit(_ engine: HelperEngine) {
        guard !stopping else { return }
        let decision = policies[engine, default: HelperRestartPolicy(backoff: configuration.backoff)].exited(at: ProcessInfo.processInfo.systemUptime)
        let restarting = decision != .giveUp
        log.append(engine.rawValue, restarting ? "stopped unexpectedly; restarting" : "stopped unexpectedly; gave up")
        emit(HelperEvent("exited", engine: engine, ["restarting": .bool(restarting)]))
        switch decision {
        case .restart(let delay):
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                self?.respawn(engine)
            }
        case .giveUp:
            emit(HelperEvent("workerFailed", engine: engine, ["message": .string(failureMessage(engine))]))
        }
    }

    /// Starts `engine` again unless something else already did, then says `restarted` (the
    /// coordinator reloads the model after a speech worker restart).
    private func respawn(_ engine: HelperEngine) {
        guard !stopping else { return }
        var failure: String?
        // Removed on purpose meanwhile (restart): the next request starts it.
        if let process = processes[engine], !process.isRunning {
            do { try startWorker(engine) } catch { failure = "\(error)" }
        }
        policies[engine]?.restarting = false
        if let failure {
            emit(HelperEvent("log", engine: engine, ["message": .string(failure)]))
            unexpectedExit(engine)
        } else {
            emit(HelperEvent("restarted", engine: engine))
        }
    }
}
