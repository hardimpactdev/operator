import AVFoundation

/// Capture boundary for the app driver; tests supply samples without opening a microphone.
protocol DictationRecording: AnyObject {
    var running: Bool { get }
    var silentFor: TimeInterval { get }
    var level: Float { get }
    var capturedSeconds: Double { get }
    var onEvent: ((String) -> Void)? { get set }
    /// 25 ms loudness windows measured since the last call: end time (uptime) and RMS.
    func drainLoudness() -> [(end: TimeInterval, rms: Float)]
    func requestPermission() async -> Bool
    /// Granted already: no system sheet, no await.
    var permissionGranted: Bool { get }
    /// When the running capture got its first samples (system uptime), for the start timing.
    var firstCaptureUptime: TimeInterval? { get }
    func start() throws
    /// Starts the microphone off the main thread and calls `done` on the main queue (nil on
    /// success). A capture begun before it runs takes the first samples the engine delivers.
    func startInBackground(_ done: @escaping @MainActor (Error?) -> Void)
    func stop()
    func beginCapture(sink: (([Int16]) -> Void)?)
    func setPaused(_ on: Bool)
    /// Ends the capture and hands over its samples (the caller owns them; `Recorder.wav` encodes).
    func endCapture() -> [Int16]
}

/// The microphone, as 16 kHz mono 16-bit samples (what the Operator server's models take).
///
/// The engine can run without capturing: a keyboard session keeps it running, so iOS lets the
/// app stay in the background with the microphone open, and a dictation starts at once.
extension DictationRecording {
    func drainLoudness() -> [(end: TimeInterval, rms: Float)] { [] }
    var permissionGranted: Bool { false }
    var firstCaptureUptime: TimeInterval? { nil }
    func startInBackground(_ done: @escaping @MainActor (Error?) -> Void) {
        let error: Error?
        do { try start(); error = nil } catch let failure { error = failure }
        DispatchQueue.main.async { MainActor.assumeIsolated { done(error) } }
    }
}

final class Recorder: DictationRecording {
    static let rate: Double = 16000

    /// Replaced after iOS resets its media services (the old engine no longer works).
    private var engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Int16] = []
    private var capturing = false
    /// A paused capture keeps its samples and the engine runs on, but takes nothing in.
    private var paused = false
    /// Gets each captured chunk as it arrives (on the audio thread), in order: the dictation's
    /// stream to the server. The samples are kept as well, for the upload when the stream fails.
    private var sink: (([Int16]) -> Void)?
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Recorder.rate, channels: 1, interleaved: false)!
    /// When the microphone last delivered audio (system uptime, under `lock`).
    private var lastAudio: TimeInterval = 0
    /// `start()` was called and `stop()` was not: the microphone should be on.
    private var wanted: Bool {
        get { lock.withLock { wantedFlag } }
        set { lock.withLock { wantedFlag = newValue } }
    }
    private var wantedFlag = false
    private var firstCapture: TimeInterval?
    var firstCaptureUptime: TimeInterval? { lock.withLock { firstCapture } }
    /// Every engine and audio session change runs here, in order. Activating the session and
    /// starting the engine takes a noticeable moment on a phone (more with Bluetooth); on the main
    /// thread it held the note's recording state back after the tap (2026-11-11).
    private let audioQueue = DispatchQueue(label: "com.nckrtl.operator.audio", qos: .userInteractive)
    private var observers: [NSObjectProtocol] = []

    private var meterLevel: Float = 0
    var level: Float { lock.withLock { meterLevel } }
    private var captureGeneration = 0
    // Read and written only by the tap.
    private var meterGeneration = -1
    private var gate = SpeechGate()
    /// 25 ms RMS windows for the Live Activity (build 16), drained by `drainLoudness`. The
    /// partial window carries over between buffers (audio thread only).
    private var windows: [(end: TimeInterval, rms: Float)] = []
    private var windowSum: Float = 0
    private var windowCount = 0
    private static let windowSamples = Int(rate * LoudnessWindows.window)
    var running: Bool { engine.isRunning }
    var permissionGranted: Bool { AVAudioApplication.shared.recordPermission == .granted }
    /// Seconds since the microphone last delivered audio (a running engine delivers every ~20 ms).
    var silentFor: TimeInterval { ProcessInfo.processInfo.systemUptime - lock.withLock { lastAudio } }
    /// Microphone events (interruptions, route changes, restarts) for `Diagnostics`; main queue.
    var onEvent: ((String) -> Void)?

    init() {
        // iOS stops the engine for a call, Siri, another app's recording or a new input route
        // (AirPods), and after a media services reset. Each time the microphone is started again;
        // without this a keyboard session went on with a dead microphone and dictations came back
        // empty (2026-10-04).
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init) == .began
            self?.onEvent?(began ? "interruption began" : "interruption ended")
            if !began { self?.recover("interruption ended") }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            onEvent?("media services reset")
            audioQueue.sync { self.engine = AVAudioEngine() }
            observeEngine()
            recover("media services reset")
        })
        observeEngine()
    }

    private var engineObserver: NSObjectProtocol?

    deinit {
        for observer in observers + [engineObserver].compactMap({ $0 }) { NotificationCenter.default.removeObserver(observer) }
    }

    /// A new input route or format (AirPods connected, another app changed the session) stops
    /// the engine; the tap must be installed again with the new input format.
    private func observeEngine() {
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.onEvent?("input changed")
            self?.recover("input changed")
        }
    }

    /// Starts the microphone again after iOS stopped it, when it should be on.
    private func recover(_ why: String) {
        audioQueue.async { [self] in
            guard wanted, !engine.isRunning else { return }
            let line: String
            do {
                try startEngine()
                line = "restarted after \(why)"
            } catch {
                line = "could not restart after \(why): \(error.localizedDescription)"
            }
            DispatchQueue.main.async { self.onEvent?(line) }
        }
    }

    func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    /// Sets the category without activating the session (no microphone indicator), so the
    /// first tap only activates it. Call at launch.
    func prepare() {
        audioQueue.async { [self] in try? setCategory() }
    }

    func start() throws {
        wanted = true
        try audioQueue.sync {
            guard wanted, !engine.isRunning else { return }
            try startEngine()
        }
    }

    func startInBackground(_ done: @escaping @MainActor (Error?) -> Void) {
        wanted = true
        audioQueue.async { [self] in
            var failure: Error?
            // A stop that came in first wins: the note was cancelled before the microphone opened.
            if wanted, !engine.isRunning {
                do { try startEngine() } catch { failure = error }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(failure) } }
        }
    }

    private func setCategory() throws {
        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP]
        if session.category != .playAndRecord || session.mode != .default || session.categoryOptions != options {
            try session.setCategory(.playAndRecord, mode: .default, options: options)
        }
        // iOS mutes haptics and system sounds during a recording; the keyboard's key taps should
        // still be felt while the keyboard session keeps the microphone on.
        if !session.allowHapticsAndSystemSoundsDuringRecording {
            try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        }
    }

    /// Also restarts a stopped engine: the input's format can differ after a route change, so the
    /// tap and the converter are made again.
    private func startEngine() throws {
        try setCategory()
        try AVAudioSession.sharedInstance().setActive(true)
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let converter = AVAudioConverter(from: inputFormat, to: format) else {
            throw RecorderError("No microphone input is available.")
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, time in
            self?.receive(buffer, converter, time: time)
        }
        engine.prepare()
        try engine.start()
        lock.withLock { lastAudio = ProcessInfo.processInfo.systemUptime }
    }

    func stop() {
        wanted = false
        lock.withLock { capturing = false; sink = nil; samples = [] }
        audioQueue.async { [self] in
            // A start queued after this stop wants the microphone again.
            guard !wanted else { return }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func beginCapture(sink: (([Int16]) -> Void)? = nil) {
        lock.withLock {
            captureGeneration += 1
            samples = []
            windows = []
            meterLevel = 0
            capturing = true
            paused = false
            firstCapture = nil
            self.sink = sink
        }
    }

    func setPaused(_ on: Bool) {
        lock.withLock {
            paused = on
            captureGeneration += 1
            meterLevel = 0
            windows = []
        }
    }

    /// Seconds captured so far (pauses excluded).
    var capturedSeconds: Double {
        lock.withLock { Double(samples.count) / Self.rate }
    }

    /// Ends the capture and hands over its samples, under the lock (a move, not a copy): a
    /// `stop()` after this cannot drop them.
    func endCapture() -> [Int16] {
        lock.withLock { () -> [Int16] in
            capturing = false
            paused = false
            sink = nil
            defer { samples = [] }
            return samples
        }
    }

    func drainLoudness() -> [(end: TimeInterval, rms: Float)] {
        lock.withLock { defer { windows = [] }; return windows }
    }

    private func receive(_ buffer: AVAudioPCMBuffer, _ converter: AVAudioConverter, time: AVAudioTime? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        let generation: Int? = lock.withLock {
            lastAudio = now
            return capturing && !paused ? captureGeneration : nil
        }
        guard let generation else { return }
        if meterGeneration != generation {
            gate.reset()
            windowSum = 0
            windowCount = 0
            meterGeneration = generation
        }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Self.rate / buffer.format.sampleRate) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = output.int16ChannelData?[0] else { return }
        let chunk = UnsafeBufferPointer(start: channel, count: Int(output.frameLength))
        var start = now - Double(chunk.count) / Self.rate
        if let time, time.isHostTimeValid {
            let host = AVAudioTime.seconds(forHostTime: time.hostTime)
            if abs(host - start) < 1 { start = host }
        }
        var measured: [(end: TimeInterval, rms: Float)] = []
        var sum: Float = 0
        for (i, sample) in chunk.enumerated() {
            let v = Float(sample) / 32768
            sum += v * v
            windowSum += v * v
            windowCount += 1
            if windowCount == Self.windowSamples {
                measured.append((start + Double(i + 1) / Self.rate, (windowSum / Float(windowCount)).squareRoot()))
                windowSum = 0
                windowCount = 0
            }
        }
        let seconds = Float(chunk.count) / Float(Self.rate)
        let rms: Float = chunk.isEmpty ? 0 : (sum / Float(chunk.count)).squareRoot()
        let reading = gate.read(rms: rms, seconds: seconds > 0 ? seconds : 0.02)
        lock.withLock {
            guard capturing, !paused, generation == captureGeneration else { return }
            windows.append(contentsOf: measured)
            if windows.count > 200 { windows.removeFirst(windows.count - 200) }
            meterLevel = reading.level
            if firstCapture == nil { firstCapture = start }
            samples.append(contentsOf: chunk)
            sink?(Array(chunk))
        }
    }

    static func wav(_ samples: [Int16]) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append("RIFF".data(using: .ascii)!); append(36 + bytes)
        data.append("WAVEfmt ".data(using: .ascii)!); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(rate)); append(UInt32(rate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append("data".data(using: .ascii)!); append(bytes)
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

struct RecorderError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
