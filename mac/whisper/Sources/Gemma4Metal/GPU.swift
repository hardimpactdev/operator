import Foundation
import Metal

import CohereMetal

/// What only this engine can report. Everything else is an `EngineError`.
public enum GemmaError: LocalizedError {
    /// The prompt and reply need more positions than the engine keeps.
    case tooLong(needed: Int, limit: Int)
    case badInput(String)

    public var errorDescription: String? {
        switch self {
        case let .tooLong(needed, limit): "The text needs \(needed) positions and the engine keeps \(limit)"
        case let .badInput(why): "The input is not usable: \(why)"
        }
    }
}

/// A place in a buffer.
struct Ref {
    let buffer: MTLBuffer
    let offset: Int
    func advanced(_ bytes: Int) -> Ref { Ref(buffer: buffer, offset: offset + bytes) }
}

/// Every kernel reads these five numbers at buffer 0.
struct Args {
    let m, n, k, offset, mode: UInt32
    init(_ m: Int = 0, _ n: Int = 0, _ k: Int = 0, _ offset: Int = 0, _ mode: Int = 0) {
        self.m = UInt32(m)
        self.n = UInt32(n)
        self.k = UInt32(k)
        self.offset = UInt32(offset)
        self.mode = UInt32(mode)
    }
}

/// The device, the precompiled kernels and the residency set that keeps the engine's memory wired.
final class GPU {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private let set: MTLResidencySet
    private var pipelines: [String: MTLComputePipelineState] = [:]
    private let renewal = DispatchQueue(label: "operator.gemma.residency", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var attached = false

    init(metallib: URL) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw EngineError.noGPU }
        guard FileManager.default.fileExists(atPath: metallib.path) else { throw EngineError.missingKernels(metallib.path) }
        self.device = device
        self.queue = queue
        set = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        let library = try device.makeLibrary(URL: metallib)
        for name in library.functionNames {
            guard let function = library.makeFunction(name: name) else { throw EngineError.missingKernels("\(metallib.path): \(name)") }
            pipelines[name] = try device.makeComputePipelineState(function: function)
        }
    }

    func pipeline(_ name: String) throws -> MTLComputePipelineState {
        guard let state = pipelines[name] else { throw EngineError.missingKernels("kernel \(name)") }
        return state
    }

    /// A shared buffer in the residency set. The caller commits the set once its allocations are in.
    func allocate(_ bytes: Int) throws -> Ref {
        guard bytes > 0, let buffer = device.makeBuffer(length: bytes, options: .storageModeShared) else {
            throw EngineError.gpu("no buffer of \(bytes) bytes")
        }
        set.addAllocation(buffer)
        return Ref(buffer: buffer, offset: 0)
    }

    func add(_ buffer: MTLBuffer) { set.addAllocation(buffer) }
    func remove(_ buffer: MTLBuffer) { set.removeAllocation(buffer) }

    /// Makes the set's current allocations resident. The first call attaches the set to the queue and
    /// starts the renewal, strictly after the commit: a renewal never sees an uncommitted set.
    func commit() {
        set.commit()
        set.requestResidency()
        guard !attached else { return }
        attached = true
        queue.addResidencySet(set)
        let source = DispatchSource.makeTimerSource(queue: renewal)
        source.schedule(deadline: .now() + 1, repeating: 1)
        // The timer holds the set, not the GPU: no cycle, and `deinit` stops it before the set goes.
        source.setEventHandler { [set] in set.requestResidency() }
        source.resume()
        timer = source
    }

    deinit {
        timer?.cancel()
        // The handler never runs after this returns.
        renewal.sync {}
        guard attached else { return }
        queue.removeResidencySet(set)
        set.endResidency()
    }
}

/// One command buffer with one compute encoder. The CPU reads what it wrote only after `finish` returns.
final class Pass {
    private let gpu: GPU
    private let commands: MTLCommandBuffer
    private let encoder: MTLComputeCommandEncoder
    private var bound = [Ref?](repeating: nil, count: 10)

    init(_ gpu: GPU) throws {
        guard let commands = gpu.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else {
            throw EngineError.gpu("no command buffer")
        }
        self.gpu = gpu
        self.commands = commands
        self.encoder = encoder
    }

    /// Dispatches `x` by `y` threadgroups of `threads`. A buffer that is already bound only moves its offset.
    func run(_ name: String, _ args: Args, _ buffers: [Ref], _ x: Int, _ y: Int = 1, _ threads: Int = 256) throws {
        var parameters = args
        encoder.setComputePipelineState(try gpu.pipeline(name))
        encoder.setBytes(&parameters, length: MemoryLayout<Args>.size, index: 0)
        for (index, ref) in buffers.enumerated() {
            if let old = bound[index], old.buffer === ref.buffer {
                if old.offset != ref.offset { encoder.setBufferOffset(ref.offset, index: index + 1) }
            } else {
                encoder.setBuffer(ref.buffer, offset: ref.offset, index: index + 1)
            }
            bound[index] = ref
        }
        encoder.dispatchThreadgroups(MTLSize(width: x, height: y, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
    }

    /// Ends the encoder without running anything (an error while encoding).
    func abandon() { encoder.endEncoding() }

    func finish() throws {
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw EngineError.gpu(error.localizedDescription) }
        guard commands.status == .completed else { throw EngineError.gpu("the command buffer did not complete") }
    }
}

/// Copies between buffers on the GPU and waits, so a CPU read after it is safe.
func copy(_ gpu: GPU, _ moves: [(from: Ref, to: Ref, bytes: Int)]) throws {
    guard let commands = gpu.queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else {
        throw EngineError.gpu("no command buffer")
    }
    for move in moves where move.bytes > 0 {
        blit.copy(from: move.from.buffer, sourceOffset: move.from.offset, to: move.to.buffer, destinationOffset: move.to.offset, size: move.bytes)
    }
    blit.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    if let error = commands.error { throw EngineError.gpu(error.localizedDescription) }
    guard commands.status == .completed else { throw EngineError.gpu("the copy did not complete") }
}
