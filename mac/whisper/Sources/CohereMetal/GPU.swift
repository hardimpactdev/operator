import Foundation
import Metal
import QuartzCore

public enum EngineError: LocalizedError {
    case noGPU, missingKernels(String), missingModel(String), badModel(String), gpu(String)

    public var errorDescription: String? {
        switch self {
        case .noGPU: "No Metal GPU"
        case let .missingKernels(path): "No precompiled kernels at \(path)"
        case let .missingModel(path): "No model at \(path)"
        case let .badModel(why): "The model is not usable: \(why)"
        case let .gpu(why): "The GPU could not do the work: \(why)"
        }
    }
}

/// A place in a buffer.
struct Ref {
    let buffer: MTLBuffer
    let offset: Int

    static func + (ref: Ref, bytes: Int) -> Ref { Ref(buffer: ref.buffer, offset: ref.offset + bytes) }
    var pointer: UnsafeMutableRawPointer { buffer.contents() + offset }
}

/// What a multiply does with a product before it stores it (`EPI` in Kernels.metal).
enum Epilogue: Int32 { case store, swiglu, glu, silu, residual, float, argmax, residualBF16 }

/// The Metal device, the precompiled kernels, and their pipelines.
final class GPU {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private let library: MTLLibrary
    private var pipelines: [String: MTLComputePipelineState] = [:]

    /// `metallib`: the precompiled kernels (scripts/build-cohere-metal.sh). Default: `cohere-kernels.metallib`
    /// next to the executable. Nothing compiles from source at launch.
    init(metallib: URL?) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw EngineError.noGPU }
        self.device = device
        self.queue = queue
        let url = metallib ?? URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("cohere-kernels.metallib")
        guard FileManager.default.fileExists(atPath: url.path) else { throw EngineError.missingKernels(url.path) }
        library = try device.makeLibrary(URL: url)
    }

    /// A kernel's pipeline, specialized for an epilogue and the kernel's switch (`HAS_BIAS` or `NORM`).
    func pipeline(_ name: String, _ epilogue: Epilogue? = nil, bias: Bool? = nil, norm: Bool? = nil) throws -> MTLComputePipelineState {
        let key = "\(name) \(epilogue?.rawValue ?? -1) \(bias ?? false) \(norm ?? false)"
        if let made = pipelines[key] { return made }
        let constants = MTLFunctionConstantValues()
        if var value = epilogue?.rawValue { constants.setConstantValue(&value, type: .int, index: 0) }
        if var value = bias { constants.setConstantValue(&value, type: .bool, index: 1) }
        if var value = norm { constants.setConstantValue(&value, type: .bool, index: 2) }
        let state = try device.makeComputePipelineState(function: library.makeFunction(name: name, constantValues: constants))
        pipelines[key] = state
        return state
    }
}

/// Encodes dispatches into command buffers on one queue. `commit` sends what is encoded so far to the GPU, so it
/// starts while the CPU encodes the rest.
final class Pass {
    private let queue: MTLCommandQueue
    private var encoder: MTLComputeCommandEncoder?
    private var bound = [(buffer: ObjectIdentifier, offset: Int)?](repeating: nil, count: 8)
    /// Every command buffer committed so far, in order.
    private(set) var committed: [MTLCommandBuffer] = []
    /// When the first command buffer was committed (`CACurrentMediaTime`).
    private(set) var firstCommit = 0.0
    private var current: MTLCommandBuffer?
    /// Metal gave no command buffer or encoder. Later dispatches are dropped, and `wait` throws.
    private(set) var failed = false

    init(_ queue: MTLCommandQueue) { self.queue = queue }

    private func open() -> MTLComputeCommandEncoder? {
        if let encoder { return encoder }
        guard !failed, let buffer = queue.makeCommandBuffer(), let made = buffer.makeComputeCommandEncoder() else {
            failed = true
            return nil
        }
        current = buffer
        encoder = made
        for index in bound.indices { bound[index] = nil }
        return made
    }

    func commit() {
        guard let encoder, let current else { return }
        encoder.endEncoding()
        if committed.isEmpty { firstCommit = CACurrentMediaTime() }
        current.commit()
        committed.append(current)
        self.encoder = nil
        self.current = nil
    }

    /// How many command buffers are committed: the next one's place in `committed`.
    var commits: Int { committed.count }

    /// Waits for the command buffer at this place in `committed`, when there is one (a failed pass commits none).
    func wait(forCommit index: Int) {
        if committed.indices.contains(index) { committed[index].waitUntilCompleted() }
    }

    /// Waits for everything committed. Throws the first GPU error.
    func wait() throws {
        committed.last?.waitUntilCompleted()
        if failed { throw EngineError.gpu("no command buffer") }
        if let error = committed.compactMap(\.error).first { throw error }
    }

    /// Binds `buffers` at indices 0..<n and `parameters` at n. A buffer that is already bound only moves its offset.
    private func bind<P>(_ pipeline: MTLComputePipelineState, _ buffers: [Ref], _ parameters: P) -> MTLComputeCommandEncoder? {
        guard let encoder = open() else { return nil }
        encoder.setComputePipelineState(pipeline)
        for (index, ref) in buffers.enumerated() {
            let id = ObjectIdentifier(ref.buffer)
            if let was = bound[index], was.buffer == id {
                if was.offset != ref.offset { encoder.setBufferOffset(ref.offset, index: index) }
            } else {
                encoder.setBuffer(ref.buffer, offset: ref.offset, index: index)
            }
            bound[index] = (id, ref.offset)
        }
        withUnsafeBytes(of: parameters) { encoder.setBytes($0.baseAddress!, length: $0.count, index: buffers.count) }
        if buffers.count < bound.count { bound[buffers.count] = nil }
        return encoder
    }

    /// One dispatch of `groups` threadgroups (width, height, depth) of `threads` threads.
    func run<P>(_ pipeline: MTLComputePipelineState, _ buffers: [Ref], _ parameters: P, groups: (Int, Int, Int), threads: Int) {
        bind(pipeline, buffers, parameters)?.dispatchThreadgroups(
            MTLSize(width: groups.0, height: groups.1, depth: groups.2), threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
    }

    /// One dispatch whose threadgroup counts the GPU reads from `sizes` when it runs.
    func run<P>(_ pipeline: MTLComputePipelineState, _ buffers: [Ref], _ parameters: P, sizes: Ref, threads: Int) {
        bind(pipeline, buffers, parameters)?.dispatchThreadgroups(
            indirectBuffer: sizes.buffer, indirectBufferOffset: sizes.offset, threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
    }
}
