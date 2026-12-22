import Foundation
import AVFoundation
import CoreAudio
import Synchronization

/// Input devices from CoreAudio. UIDs persist across reconnects; AudioDeviceIDs do not.
enum Microphones {
    struct Device { let id: AudioDeviceID; let uid: String; let name: String; let bluetooth: Bool }

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var property = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var property = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &property, 0, nil, &size, &value) == noErr ? value : nil
    }
    static func isAlive(_ id: AudioDeviceID) -> Bool { uint32(id, kAudioDevicePropertyDeviceIsAlive) == 1 }
    static func nominalRate(_ id: AudioDeviceID) -> Double? {
        var property = address(kAudioDevicePropertyNominalSampleRate)
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &property, 0, nil, &size, &value) == noErr ? value : nil
    }
    static func inputChannels(_ id: AudioDeviceID) -> Int {
        var property = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &property, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let list = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { list.deallocate() }
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, list) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(list.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func all() -> [Device] {
        var property = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard inputChannels(id) > 0, uint32(id, kAudioDevicePropertyIsHidden) != 1,
                  let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let transport = uint32(id, kAudioDevicePropertyTransportType)
            return Device(id: id, uid: uid, name: string(id, kAudioObjectPropertyName) ?? uid,
                          bluetooth: transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE)
        }
    }
    static func defaultID() -> AudioDeviceID? {
        uint32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice).flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }
    static func payload() -> [String: Any] {
        let fallback = defaultID()
        let devices = all()
        return ["devices": devices.map { ["uid": $0.uid, "name": $0.name, "bluetooth": $0.bluetooth] },
                "defaultUid": devices.first { $0.id == fallback }?.uid ?? ""]
    }
    /// Calls `changed` on the main queue when devices connect/disconnect or the system default input changes.
    static func watch(_ changed: @escaping () -> Void) {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var property = address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &property, .main) { _, _ in changed() }
        }
    }
}

/// One recording's input: the microphone, or a test file (`OPERATOR_TEST_AUDIO`).
protocol AudioCapture: AnyObject {
    var deviceName: String { get }
    var bluetooth: Bool { get }
    var fellBack: Bool { get }
    /// Seconds of audio captured so far (the native audio clock).
    var currentTime: Double { get }
    /// Called on the capture queue when a recording's first audio arrives.
    var onFirstAudio: (() -> Void)? { get set }
    /// Points the capture at a session in `sessions`. Call `start()` next. `listener` also gets
    /// each block of 16-bit samples, on the capture queue (pause detection).
    func begin(session: String, sessions: AudioSessions, listener: (([Int16]) -> Void)?)
    func start() throws
    /// Next meter frame: one loudness, 0 for room noise. The Mac's bars draw from this level
    /// alone, so no band spectrum is computed (the iPhone recorder keeps its own `VoiceBands`).
    func level() -> Double
    /// Stops capture; every captured sample is in the session when this returns.
    func stop()
}

/// What every capture does with 16 kHz mono float samples, on its serial capture queue:
/// meter slices, the audio clock, and 16-bit samples appended to the recording's session (and
/// handed to the listener, if any).
/// The 16-bit conversion is AVAudioFile's (round half away from zero, clamped), so the samples
/// equal what the former WAV recordings held.
final class CaptureBuffer {
    // A new frame every 20 ms. The hop buffer is reserved once: allocating on the
    // audio thread was stopping the device, so nothing reached the bars.
    private static let hop = 320
    private let lock = NSLock()
    private var frames = 0
    private var hopSamples: [Float] = []
    private var slices: [Double] = []
    private var lastLevel = 0.0
    private var gate = SpeechGate()
    private var session: String?
    private var sessions: AudioSessions?
    private var listener: (([Int16]) -> Void)?

    func begin(session: String, sessions: AudioSessions, listener: (([Int16]) -> Void)? = nil) {
        lock.lock(); defer { lock.unlock() }
        self.session = session
        self.sessions = sessions
        self.listener = listener
        frames = 0; hopSamples.removeAll(keepingCapacity: true); hopSamples.reserveCapacity(CaptureBuffer.hop); slices = []; lastLevel = 0
        gate.reset()
    }

    func end() {
        lock.lock(); defer { lock.unlock() }
        session = nil
        sessions = nil
        listener = nil
    }

    var currentTime: Double { lock.lock(); defer { lock.unlock() }; return Double(frames) / 16000 }

    static func pcm16(_ x: Float) -> Int16 {
        if x.isNaN { return 0 }
        return Int16(max(-32768, min(32767, (x * 32768).rounded(.toNearestOrAwayFromZero))))
    }

    func consume(_ data: UnsafePointer<Float>, _ n: Int) {
        lock.lock()
        guard let session, let sessions else { lock.unlock(); return }
        var pcm = [Int16](repeating: 0, count: n)
        for i in 0..<n {
            let x = data[i]
            pcm[i] = CaptureBuffer.pcm16(x)
            // A NaN or infinite sample from a device must not reach the meter's JSON.
            hopSamples.append(x.isFinite ? x : 0)
            if hopSamples.count == CaptureBuffer.hop {
                var sum: Float = 0
                for sample in hopSamples { sum += sample * sample }
                let rms: Float = (sum / Float(hopSamples.count)).squareRoot()
                let reading = gate.read(rms: rms, seconds: Float(CaptureBuffer.hop) / 16000)
                slices.append(Double(reading.level))
                hopSamples.removeAll(keepingCapacity: true)
            }
        }
        // Bound display latency if the meter falls behind.
        if slices.count > 4 { slices.removeFirst(slices.count - 4) }
        frames += n
        let listener = self.listener
        lock.unlock()
        sessions.append(session, pcm)
        listener?(pcm)
    }

    /// Next 20 ms frame. Holds the previous one when no new slice has arrived yet.
    func level() -> Double {
        lock.lock(); defer { lock.unlock() }
        if !slices.isEmpty { lastLevel = slices.removeFirst() }
        return lastLevel
    }
}

/// Hands the Core Audio I/O thread's blocks to the conversion queue without a lock or an
/// allocation on the I/O thread: one producer (the render callback) and one consumer (the serial
/// conversion queue). All memory is allocated once. Each block keeps its frame count, so the
/// converter sees exactly the blocks the device delivered, as when every callback had its own
/// buffer. When the queue falls more than `capacity` frames behind, a block is dropped and counted.
final class RenderRing: @unchecked Sendable {
    let channels: Int
    /// The largest block the producer may commit (frames per channel).
    let maxBlock: Int
    /// Frames per channel the ring holds; a power of two.
    let capacity: Int
    let blockCapacity: Int
    /// The producer renders into this, then commits. `channels` buffers of `maxBlock` floats.
    let scratch: UnsafeMutablePointer<Float>
    /// An AudioBufferList over `scratch`, for AudioUnitRender.
    let scratchList: UnsafeMutableAudioBufferListPointer
    private let samples: UnsafeMutablePointer<Float>
    private let blocks: UnsafeMutablePointer<Int>
    private let writtenFrames = Atomic<Int>(0), readFrames = Atomic<Int>(0)
    private let writtenBlocks = Atomic<Int>(0), readBlocks = Atomic<Int>(0)
    /// Frames dropped because the consumer fell behind (read and reset by the consumer).
    let dropped = Atomic<Int>(0)

    init(channels: Int, maxBlock: Int, seconds: Double, rate: Double) {
        self.channels = max(1, channels)
        self.maxBlock = max(1, maxBlock)
        var size = 1
        while size < max(Int(seconds * rate), 4 * self.maxBlock) { size <<= 1 }
        capacity = size
        blockCapacity = 2048
        scratch = .allocate(capacity: self.channels * self.maxBlock)
        scratch.initialize(repeating: 0, count: self.channels * self.maxBlock)
        samples = .allocate(capacity: self.channels * capacity)
        samples.initialize(repeating: 0, count: self.channels * capacity)
        blocks = .allocate(capacity: blockCapacity)
        blocks.initialize(repeating: 0, count: blockCapacity)
        scratchList = AudioBufferList.allocate(maximumBuffers: self.channels)
        for channel in 0..<self.channels {
            scratchList[channel] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(self.maxBlock * MemoryLayout<Float>.size),
                                               mData: UnsafeMutableRawPointer(scratch + channel * self.maxBlock))
        }
    }

    deinit {
        scratch.deallocate()
        samples.deallocate()
        blocks.deallocate()
        free(scratchList.unsafeMutablePointer)
    }

    /// Producer: sizes `scratchList` for a block of `count` frames before AudioUnitRender writes it.
    func prepare(_ count: Int) {
        for channel in 0..<channels {
            scratchList[channel].mDataByteSize = UInt32(count * MemoryLayout<Float>.size)
            scratchList[channel].mData = UnsafeMutableRawPointer(scratch + channel * maxBlock)
        }
    }

    /// Producer: queues the `count` frames now in `scratch`. False (and counted) when full.
    @discardableResult
    func commit(_ count: Int) -> Bool {
        guard count > 0, count <= maxBlock else { return count == 0 }
        let written = writtenFrames.load(ordering: .relaxed)
        let blockIndex = writtenBlocks.load(ordering: .relaxed)
        guard capacity - (written - readFrames.load(ordering: .acquiring)) >= count,
              blockCapacity - (blockIndex - readBlocks.load(ordering: .acquiring)) >= 1 else {
            dropped.add(count, ordering: .relaxed)
            return false
        }
        let start = written & (capacity - 1)
        let first = min(count, capacity - start)
        for channel in 0..<channels {
            let source = scratch + channel * maxBlock
            let ring = samples + channel * capacity
            (ring + start).update(from: source, count: first)
            if first < count { ring.update(from: source + first, count: count - first) }
        }
        blocks[blockIndex % blockCapacity] = count
        writtenFrames.store(written + count, ordering: .releasing)
        writtenBlocks.store(blockIndex + 1, ordering: .releasing)
        return true
    }

    /// Consumer: the next block, copied into `buffer` (whose format has `channels` non-interleaved
    /// float channels and room for `maxBlock` frames). False when no block is waiting.
    func pop(into buffer: AVAudioPCMBuffer) -> Bool {
        let blockIndex = readBlocks.load(ordering: .relaxed)
        guard blockIndex < writtenBlocks.load(ordering: .acquiring), let data = buffer.floatChannelData else { return false }
        let count = blocks[blockIndex % blockCapacity]
        let read = readFrames.load(ordering: .relaxed)
        let start = read & (capacity - 1)
        let first = min(count, capacity - start)
        for channel in 0..<min(channels, Int(buffer.format.channelCount)) {
            let ring = samples + channel * capacity
            data[channel].update(from: ring + start, count: first)
            if first < count { (data[channel] + first).update(from: ring, count: count - first) }
        }
        buffer.frameLength = AVAudioFrameCount(count)
        readFrames.store(read + count, ordering: .releasing)
        readBlocks.store(blockIndex + 1, ordering: .releasing)
        return true
    }

    /// Empties the ring. Only while no producer runs (the unit is stopped).
    func reset() {
        writtenFrames.store(0, ordering: .relaxed); readFrames.store(0, ordering: .relaxed)
        writtenBlocks.store(0, ordering: .relaxed); readBlocks.store(0, ordering: .relaxed)
        dropped.store(0, ordering: .relaxed)
    }
}

/// Records 16 kHz mono audio from a chosen input, or the system default, into memory.
/// Uses an input-only AUHAL unit bound to exactly that device. AVAudioEngine is avoided on
/// purpose: it builds a CADefaultDeviceAggregate from the default input *and* output, which
/// opened AirPods' microphone (forcing Bluetooth headset mode) even when another input was chosen.
/// The unit is built and initialized once and reused: a recording only points it at its session
/// and starts the device, which keeps activation short. It is not running between recordings.
final class MicrophoneCapture: AudioCapture {
    static let rate = 16000.0
    /// The UID the unit was built for; empty means the system default input.
    let requestedUID: String
    let deviceID: AudioDeviceID
    let deviceName: String
    let bluetooth: Bool
    let fellBack: Bool
    private let deviceRate: Double?
    private let deviceChannels: Int
    private let unit: AudioUnit
    private let format: AVAudioFormat
    private let queue = DispatchQueue(label: "com.nckrtl.operator.microphone", qos: .userInitiated)
    private let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: MicrophoneCapture.rate, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private let buffer = CaptureBuffer()
    /// The I/O thread's blocks on their way to `queue`, and its wake-up (no allocation, no lock).
    private let ring: RenderRing
    private let ready: DispatchSourceUserDataAdd
    /// Two converter inputs, used in turn: AVAudioConverter may still read the previous one until
    /// it asks for the next.
    private let inputs: [AVAudioPCMBuffer]
    private var nextInput = 0
    private var initialized = false, running = false, heardAudio = false
    var onFirstAudio: (() -> Void)?

    private static func check(_ status: OSStatus, _ message: String) throws {
        guard status == noErr else { throw NSError(domain: "Operator", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "\(message) (\(status))."]) }
    }

    /// The device a UID resolves to. Empty or missing uses the system default input.
    static func resolve(uid: String) -> (id: AudioDeviceID?, device: Microphones.Device?, fellBack: Bool) {
        let devices = Microphones.all()
        let chosen = uid.isEmpty ? nil : devices.first { $0.uid == uid }
        let id = chosen?.id ?? Microphones.defaultID()
        return (id, id.flatMap { id in devices.first { $0.id == id } }, !uid.isEmpty && chosen == nil)
    }

    init(uid: String) throws {
        requestedUID = uid
        let resolved = Self.resolve(uid: uid)
        fellBack = resolved.fellBack
        guard let deviceID = resolved.id else {
            throw NSError(domain: "Operator", code: 2, userInfo: [NSLocalizedDescriptionKey: "No microphone is available."])
        }
        self.deviceID = deviceID
        deviceName = resolved.device?.name ?? "System default"
        bluetooth = resolved.device?.bluetooth ?? false
        deviceRate = Microphones.nominalRate(deviceID)
        deviceChannels = Microphones.inputChannels(deviceID)

        var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw NSError(domain: "Operator", code: 3, userInfo: [NSLocalizedDescriptionKey: "Core Audio input is unavailable."])
        }
        var instance: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &instance), "Could not create the microphone input")
        guard let instance else { throw NSError(domain: "Operator", code: 3, userInfo: [NSLocalizedDescriptionKey: "Core Audio input is unavailable."]) }
        do {
            // Input only: element 1 is the device input, element 0 the (disabled) output.
            var on: UInt32 = 1, off: UInt32 = 0, id = deviceID
            let flag = UInt32(MemoryLayout<UInt32>.size)
            try Self.check(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, flag), "Could not enable microphone input")
            try Self.check(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, flag), "Could not disable audio output")
            try Self.check(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size)), "Could not open \(deviceName)")
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioUnitGetProperty(instance, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size), "Could not read \(deviceName) format")
            // AUHAL keeps the first channels when the client asks for fewer; the converter downmixes stereo.
            guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0,
                  let client = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hardware.mSampleRate, channels: min(hardware.mChannelsPerFrame, 2), interleaved: false) else {
                throw NSError(domain: "Operator", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(deviceName) has no usable input."])
            }
            var asbd = client.streamDescription.pointee
            try Self.check(AudioUnitSetProperty(instance, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, size), "Could not configure \(deviceName)")
            format = client
            var maxFrames: UInt32 = 0
            var maxSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioUnitGetProperty(instance, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &maxSize) != noErr { maxFrames = 0 }
            let block = max(Int(maxFrames), 8192)
            // Two seconds of device audio: the conversion queue never falls that far behind.
            ring = RenderRing(channels: Int(client.channelCount), maxBlock: block, seconds: 2, rate: hardware.mSampleRate)
            guard let first = AVAudioPCMBuffer(pcmFormat: client, frameCapacity: AVAudioFrameCount(block)),
                  let second = AVAudioPCMBuffer(pcmFormat: client, frameCapacity: AVAudioFrameCount(block)) else {
                throw NSError(domain: "Operator", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not prepare \(deviceName)."])
            }
            inputs = [first, second]
        } catch {
            AudioComponentInstanceDispose(instance)
            throw error
        }
        unit = instance
        ready = DispatchSource.makeUserDataAddSource(queue: queue)
        // Fully initialized from here, so a failure below runs deinit, which disposes the unit.
        // Activate the source now: deinit cancels and releases it, and libdispatch crashes on
        // releasing a source that was never activated.
        ready.setEventHandler { [weak self] in self?.drain() }
        ready.activate()
        var callback = AURenderCallbackStruct(inputProc: { context, flags, time, bus, count, _ in
            Unmanaged<MicrophoneCapture>.fromOpaque(context).takeUnretainedValue().render(flags, time, bus, count)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Could not attach to \(deviceName)")
        try Self.check(AudioUnitInitialize(unit), "Could not prepare \(deviceName)")
        initialized = true
    }

    deinit {
        if running { AudioOutputUnitStop(unit) }
        if initialized { AudioUnitUninitialize(unit) }
        AudioComponentInstanceDispose(unit)
        ready.cancel()
    }

    /// Whether the unit still fits its device: it is connected, still the default input when
    /// no UID was chosen, and has the same rate and channels. A few property reads, under 1 ms.
    func stillValid() -> Bool {
        guard !fellBack, Microphones.isAlive(deviceID) else { return false }
        if requestedUID.isEmpty && Microphones.defaultID() != deviceID { return false }
        return Microphones.nominalRate(deviceID) == deviceRate && Microphones.inputChannels(deviceID) == deviceChannels
    }

    var currentTime: Double { buffer.currentTime }

    func begin(session: String, sessions: AudioSessions, listener: (([Int16]) -> Void)?) {
        // The queue is idle between recordings; reset what the last one left behind.
        queue.sync {
            ring.reset()
            converter?.reset()
            heardAudio = false
            buffer.begin(session: session, sessions: sessions, listener: listener)
        }
    }

    func start() throws {
        running = true
        do {
            try Self.check(AudioOutputUnitStart(unit), "Could not start \(deviceName)")
        } catch {
            running = false
            queue.sync { buffer.end() }
            throw error
        }
    }

    /// Core Audio I/O thread: render into preallocated memory, queue the block, wake the conversion
    /// queue. No allocation, lock or Objective-C message runs here.
    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ count: UInt32) -> OSStatus {
        let frames = Int(count)
        guard frames <= ring.maxBlock else {
            ring.dropped.add(frames, ordering: .relaxed)
            return noErr
        }
        ring.prepare(frames)
        let status = AudioUnitRender(unit, flags, time, bus, count, ring.scratchList.unsafeMutablePointer)
        guard status == noErr else { return status }
        if ring.commit(frames) { ready.add(data: 1) }
        return noErr
    }

    /// The conversion queue: every queued block, in order.
    private func drain() {
        while true {
            let input = inputs[nextInput]
            guard ring.pop(into: input) else { break }
            nextInput = 1 - nextInput
            write(input)
        }
        let dropped = ring.dropped.exchange(0, ordering: .relaxed)
        if dropped > 0 {
            try? FileHandle.standardError.write(contentsOf: Data("operator-native: microphone dropped \(dropped) frames (conversion fell behind)\n".utf8))
        }
    }

    private func write(_ input: AVAudioPCMBuffer) {
        if !heardAudio { heardAudio = true; onFirstAudio?() }
        if converter == nil {
            converter = AVAudioConverter(from: input.format, to: output)
            converter?.downmix = true
        }
        guard let converter, input.frameLength > 0,
              let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(Double(input.frameLength) * MicrophoneCapture.rate / input.format.sampleRate) + 32) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return input
        }
        guard error == nil, converted.frameLength > 0, let data = converted.floatChannelData?[0] else { return }
        buffer.consume(data, Int(converted.frameLength))
    }

    func level() -> Double { buffer.level() }

    /// Stops the device. The unit stays initialized for the next recording.
    func stop() {
        guard running else { return }
        running = false
        // AudioOutputUnitStop returns after the last input callback, so no render runs past this point.
        AudioOutputUnitStop(unit)
        // Convert what is still queued so every sample is in the session before `audio` is emitted.
        queue.sync { drain(); buffer.end() }
    }
}

/// Test input for Macs without a microphone: `OPERATOR_TEST_AUDIO=<audio file>` makes operator-native
/// feed that file instead of the device, in real time (then silence until the recording stops),
/// through the same meter, pause detection and session code. Only read when that variable is set.
final class TestAudioCapture: AudioCapture {
    let deviceName: String
    let bluetooth = false
    let fellBack = false
    var onFirstAudio: (() -> Void)?
    private let samples: [Float]
    private let buffer = CaptureBuffer()
    private let queue = DispatchQueue(label: "com.nckrtl.operator.test-audio", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var started = 0.0
    private var delivered = 0

    static var configured: URL? {
        guard let path = ProcessInfo.processInfo.environment["OPERATOR_TEST_AUDIO"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// Reads the whole file as 16 kHz mono float (converting other formats).
    init(url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw NSError(domain: "Operator", code: 4, userInfo: [NSLocalizedDescriptionKey: "Cannot read \(url.path)."])
        }
        try file.read(into: input)
        var floats: [Float]
        if file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1, let data = input.floatChannelData?[0] {
            floats = Array(UnsafeBufferPointer(start: data, count: Int(input.frameLength)))
        } else {
            guard let converter = AVAudioConverter(from: file.processingFormat, to: target),
                  let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(input.frameLength) * 16000 / file.processingFormat.sampleRate) + 1024) else {
                throw NSError(domain: "Operator", code: 4, userInfo: [NSLocalizedDescriptionKey: "Cannot convert \(url.path)."])
            }
            converter.downmix = true
            var supplied = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if supplied { status.pointee = .endOfStream; return nil }
                supplied = true; status.pointee = .haveData; return input
            }
            if let error { throw error }
            floats = Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
        }
        samples = floats
        deviceName = "Test audio (\(url.lastPathComponent))"
    }

    var currentTime: Double { buffer.currentTime }

    func begin(session: String, sessions: AudioSessions, listener: (([Int16]) -> Void)?) {
        queue.sync {
            delivered = 0
            buffer.begin(session: session, sessions: sessions, listener: listener)
        }
    }

    func start() throws {
        started = Date().timeIntervalSinceReferenceDate
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Device-like buffers: about every 10 ms, as many samples as real time allows.
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    private func tick() {
        let due = Int((Date().timeIntervalSinceReferenceDate - started) * 16000)
        guard due > delivered else { return }
        if delivered == 0 { onFirstAudio?() }
        var chunk = [Float](repeating: 0, count: due - delivered)
        if delivered < samples.count {
            let end = min(due, samples.count)
            chunk.replaceSubrange(0..<(end - delivered), with: samples[delivered..<end])
        }
        chunk.withUnsafeBufferPointer { buffer.consume($0.baseAddress!, $0.count) }
        delivered = due
    }

    func level() -> Double { buffer.level() }

    func stop() {
        timer?.cancel()
        timer = nil
        queue.sync { buffer.end() }
    }
}
