#if DEBUG
import SwiftUI
import ActivityKit

/// A synthetic Live Activity for device UI tests. No microphone audio, server or note writes.
///
/// Modes (launch arguments):
/// - default: speech-like pulses, straight into the meter.
/// - `-recordingEnvelopeScript`: a timed script of words, gaps and continuous speech, turned into
///   100 ms "microphone buffers" and run through the production `SpeechGate` and the same
///   `RecordingLive.sample`/`sync` calls `Dictation.tick` makes.
/// - `-recordingEnvelopeConstant`: a steady speech level (no invented motion may appear).
/// - `-recordingEnvelopeStale`: speech, then the buffers stop while the last level stays.
/// - `-recordingEnvelopeRandom`: a different speech level every 100 ms, so every snapshot
///   differs and each visible frame can be matched to the snapshot it shows (cadence check).
/// - `-recordingTimerOnly`: no meter publication at all.
/// `-recordingCheckSecondActivity` adds a second, still activity, so the system shows the first
/// one in the minimal presentation.
/// The script, every buffer and every submitted state are logged with their uptime to
/// Library/Caches/envelope-check.jsonl.
struct RecordingActivityCheckView: View {
    @StateObject private var check = RecordingActivityCheck()

    var body: some View {
        VStack(spacing: 20) {
            Text("Recording check: \(check.status)")
                .accessibilityIdentifier("recordingCheckState")
            Button("End recording check") { check.end() }
            // The app's recording row (NotesView), with the same VoiceWaveform fed the same
            // level, so the lock screen can be compared with the in-app footer.
            HStack(spacing: 8) {
                Circle().fill(.white.opacity(0.14)).frame(width: 44, height: 44)
                Capsule().fill(.white.opacity(0.14)).frame(width: 64, height: 44)
                VoiceWaveform(color: .white) { [weak check] in
                    .init(level: check?.paused == true ? 0 : check?.currentLevel ?? 0,
                          phase: check?.paused == true ? .paused : .recording)
                }
                .padding(.horizontal, (44 - 15) / 2)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(.white.opacity(0.14), in: Capsule())
                Capsule().fill(Color(red: 1, green: 69 / 255, blue: 58 / 255)).frame(width: 116, height: 44)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.black)
            .accessibilityIdentifier("appRecordingRow")
        }
        .onAppear { check.start() }
    }
}

/// The scripted speaker: amplitude over time, repeating every `cycle` seconds.
struct EnvelopeScript {
    /// A quiet room, below the gate's −60 dBFS minimum.
    static let noise = 0.0006
    static let loud = 0.04
    static let cycle = 5.65
    /// Seconds within each cycle: 2 s silence, one 300 ms word, 600 ms gap, two 200 ms words
    /// 250 ms apart, 600 ms gap, 1.5 s continuous speech; the next cycle's 2 s silence follows.
    static let events: [(start: Double, end: Double, kind: String)] = [
        (2.0, 2.3, "word"), (2.9, 3.1, "word"), (3.35, 3.55, "word"), (4.15, 5.65, "continuous")
    ]

    static func amplitude(at t: Double) -> Double {
        let local = t.truncatingRemainder(dividingBy: cycle)
        guard let event = events.first(where: { local >= $0.start && local < $0.end }) else { return noise }
        if event.kind == "word" { return loud }
        // Syllables at four per second, never below the gate.
        return loud * (0.55 + 0.45 * abs(sin(.pi * 4 * (local - event.start))))
    }

    /// RMS of the script over one buffer, as the recorder computes it over real samples.
    static func rms(from start: Double, to end: Double) -> Double {
        let steps = max(1, Int(((end - start) * 1000).rounded()))
        var sum = 0.0
        for i in 0..<steps {
            let a = amplitude(at: start + (Double(i) + 0.5) / 1000)
            sum += a * a
        }
        return (sum / Double(steps)).squareRoot()
    }
}

@MainActor private final class RecordingActivityCheck: ObservableObject {
    @Published var status = "starting"
    private var observer: SignalObserver?
    private var timer: Timer?
    private let arguments = ProcessInfo.processInfo.arguments
    private var timerOnly: Bool { arguments.contains("-recordingTimerOnly") }
    private var mode: String {
        for name in ["Script", "Constant", "Stale", "Random"] where arguments.contains("-recordingEnvelope\(name)") {
            return name.lowercased()
        }
        return "pulses"
    }
    private(set) var paused = false
    /// The level the meter got on the last tick (for the in-app row above).
    private(set) var currentLevel: Float = 0
    private var elapsed = 15.0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var gate = SpeechGate()
    private var scriptOrigin: TimeInterval = 0
    private var nextBuffer: TimeInterval = 0
    private var lastBuffer: TimeInterval = 0
    private var heldLevel: Float = 0
    private var windows: [(end: TimeInterval, rms: Float)] = []
    private var lastWindow: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var log: FileHandle?

    func start() {
        if timerOnly { elapsed = 754 }
        // The fixture has no audio session. Keep it alive so suspension cannot be mistaken for a
        // frozen system widget. (In the iOS 27 simulator it kept running for nine minutes.)
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Recording activity check") { [weak self] in
            self?.end()
        }
        openLog()
        observer = SignalObserver([.pause, .resume, .stop, .cancel]) { [weak self] signal in
            guard let self else { return }
            var actions = UserDefaults.standard.stringArray(forKey: "recordingActivityCheck.actions") ?? []
            actions.append(String(describing: signal))
            UserDefaults.standard.set(Array(actions.suffix(20)), forKey: "recordingActivityCheck.actions")
            write(["kind": "signal", "t": ProcessInfo.processInfo.systemUptime, "signal": String(describing: signal)])
            switch signal {
            case .pause: paused = true; status = "paused"
            case .resume: paused = false; status = "recording"
            case .stop, .cancel: end(); return
            default: return
            }
            RecordingLive.sync(recording: true, paused: paused, elapsed: elapsed)
        }
        RecordingLive.sync(recording: false, paused: false, elapsed: 0)
        RecordingLive.onSubmit = { [weak self] state, now in
            self?.write(["kind": "submit", "t": now, "paused": state.paused, "newestBin": max(0, Int((now - (self?.scriptOrigin ?? now)) / 0.1)),
                         "bars": (state.bars ?? []).map(Int.init)])
        }
        RecordingLive.onComplete = { [weak self] now in self?.write(["kind": "complete", "t": now]) }
        // Finish ending any old test activity before requesting this one.
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            status = "recording"
            let now = ProcessInfo.processInfo.systemUptime
            scriptOrigin = now
            nextBuffer = now + 0.037
            lastBuffer = now
            // Wall clock with uptime: the system timer's digits change on whole seconds after the
            // timer origin, which calibrates the video clock against this log.
            write(["kind": "clock", "t": ProcessInfo.processInfo.systemUptime, "wall": Date().timeIntervalSince1970,
                   "elapsed": elapsed])
            write(["kind": "script", "t": now, "mode": mode, "cycle": EnvelopeScript.cycle,
                   "events": EnvelopeScript.events.map { ["start": $0.start, "end": $0.end, "kind": $0.kind] },
                   "interval": RecordingLive.publishInterval])
            RecordingLive.sync(recording: true, paused: false, elapsed: elapsed)
            if arguments.contains("-recordingCheckSecondActivity") { requestSecondActivity() }
            timer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        }
    }

    private func tick() {
        guard status != "ended" else { return }
        if !paused { elapsed += 0.02 }
        if timerOnly { return } // Native timer runs without any ActivityKit meter publication.
        let now = ProcessInfo.processInfo.systemUptime
        let level: Float
        let age: TimeInterval
        switch mode {
        case "script", "stale":
            // Buffers of 100 ms, as the phone's microphone delivers them, through the real gate.
            while now >= nextBuffer + 0.1 {
                let from = nextBuffer - scriptOrigin
                if mode == "stale", from > 16.3 { break } // stops mid-speech (third cycle); the level stays
                let rms = Float(EnvelopeScript.rms(from: from, to: from + 0.1))
                // The recorder keeps reading the gate during a pause, as production does.
                let reading = gate.read(rms: rms, seconds: 0.1)
                heldLevel = reading.level
                lastBuffer = nextBuffer + 0.1
                write(["kind": "buffer", "t": lastBuffer, "from": from, "rms": Double(rms),
                       "level": Double(reading.level), "speech": reading.speech])
                // Four 25 ms windows of the same buffer, as the recorder measures them.
                for k in 0..<4 {
                    let start = from + Double(k) * 0.025
                    windows.append((scriptOrigin + start + 0.025, Float(EnvelopeScript.rms(from: start, to: start + 0.025))))
                }
                nextBuffer += 0.1
            }
            level = heldLevel
            age = max(0, now - lastBuffer)
        case "constant":
            level = 0.04
            age = 0
        case "random":
            // A fixed pseudo-random speech level per 100 ms of script time, never silence.
            var x = UInt64(max(0, (now - scriptOrigin) / 0.1)) &* 6364136223846793005 &+ 1442695040888963407
            x ^= x >> 33
            level = Float(0.017 + 0.038 * Double(x % 1000) / 1000)
            age = 0
        default:
            // Speech-like pulses expose slow or missing lock-screen updates.
            level = Float(0.006 + 0.025 * (1 + sin(elapsed * 12)))
            age = 0
        }
        if mode != "script", mode != "stale" {
            // Other modes: one 25 ms window per 25 ms, with the level as its RMS.
            while now - lastWindow >= 0.025 {
                lastWindow += 0.025
                windows.append((lastWindow, level))
            }
        }
        currentLevel = age > LoudnessWindows.staleAfter ? 0 : level
        RecordingLive.ingest(windows, paused: paused)
        RecordingLive.sample(level: paused ? 0 : level, audioAge: age, paused: paused)
        windows = []
        RecordingLive.sync(recording: true, paused: paused, elapsed: elapsed)
    }

    private func requestSecondActivity() {
        let state = RecordingAttributes.ContentState(paused: true, elapsed: 42, timerOrigin: Date().addingTimeInterval(-42))
        _ = try? Activity.request(attributes: RecordingAttributes(started: Date().addingTimeInterval(-42)),
                                  content: ActivityContent(state: state, staleDate: nil), pushType: nil)
    }

    private func openLog() {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let url = caches.appendingPathComponent("envelope-check.jsonl")
        try? FileManager.default.removeItem(at: url)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        log = try? FileHandle(forWritingTo: url)
    }

    private func write(_ record: [String: Any]) {
        guard let log, let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        log.write(data)
        log.write(Data([0x0A]))
    }

    func end() {
        guard status != "ended" else { return }
        status = "ended"
        timer?.invalidate()
        timer = nil
        write(["kind": "end", "t": ProcessInfo.processInfo.systemUptime])
        RecordingLive.onSubmit = nil
        RecordingLive.onComplete = nil
        RecordingLive.sync(recording: false, paused: false, elapsed: elapsed)
        try? log?.close()
        log = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }
}
#endif
