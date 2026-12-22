import Foundation

/// A `model.safetensors` file, mapped while the model loads (also read by Gemma4Metal). Every header field is checked before use: a corrupt
/// or truncated file throws, it never traps.
public final class SafeTensors {
    public struct Tensor {
        public let start: Int, count: Int  // bytes
    }

    /// An MLX 8-bit matrix: uint8 weights packed in U32, and a BF16 scale and bias per row and group of 64.
    struct Quantized {
        let weights: Tensor, scales: Tensor, biases: Tensor
        let rows: Int, cols: Int
    }

    public let base: UnsafeRawPointer
    private let length: Int
    private var tensors: [String: (dtype: String, shape: [Int], tensor: Tensor)] = [:]
    private static let widths = ["BOOL": 1, "U8": 1, "I8": 1, "U16": 2, "I16": 2, "F16": 2, "BF16": 2, "U32": 4, "I32": 4, "F32": 4,
                                 "U64": 8, "I64": 8, "F64": 8]

    public init(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw EngineError.missingModel(url.path) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, let length = Int(exactly: info.st_size), length > 8 else {
            throw EngineError.badModel("model.safetensors is too short")
        }
        guard let mapped = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0), mapped != MAP_FAILED else { throw EngineError.badModel("mmap failed") }
        var tensors = self.tensors
        do {
            // The header: its length as 8 bytes, then that much JSON. Sizes are compared by subtraction, so none can overflow.
            guard let headerLength = Int(exactly: mapped.loadUnaligned(as: UInt64.self)), headerLength > 0, headerLength <= length - 8,
                  let root = try? JSONSerialization.jsonObject(with: Data(bytes: mapped + 8, count: headerLength)) as? [String: Any] else {
                throw EngineError.badModel("bad safetensors header")
            }
            let data = 8 + headerLength, room = length - data
            for (key, value) in root where key != "__metadata__" {
                guard let entry = value as? [String: Any], let dtype = entry["dtype"] as? String, let width = SafeTensors.widths[dtype],
                      let shape = entry["shape"] as? [Int], let offsets = entry["data_offsets"] as? [Int], offsets.count == 2,
                      offsets[0] >= 0, offsets[0] <= offsets[1], offsets[1] <= room,
                      SafeTensors.bytes(shape, width: width) == offsets[1] - offsets[0] else {
                    throw EngineError.badModel("bad safetensors entry for \(key)")
                }
                tensors[key] = (dtype, shape, Tensor(start: data + offsets[0], count: offsets[1] - offsets[0]))
            }
        } catch {
            munmap(mapped, length)
            throw error
        }
        base = UnsafeRawPointer(mapped)
        self.length = length
        self.tensors = tensors
    }

    deinit { munmap(UnsafeMutableRawPointer(mutating: base), length) }

    /// The bytes of a tensor of this shape, or nil for a negative dimension or a size no `Int` holds.
    private static func bytes(_ shape: [Int], width: Int) -> Int? {
        var bytes = width
        for dimension in shape {
            let (product, overflow) = bytes.multipliedReportingOverflow(by: dimension)
            guard dimension >= 0, !overflow else { return nil }
            bytes = product
        }
        return bytes
    }

    /// A tensor of this type and size, and of this shape when one is given.
    public func tensor(_ name: String, _ dtype: String, bytes: Int, shape: [Int]? = nil) throws -> Tensor {
        guard let found = tensors[name], found.dtype == dtype, found.tensor.count == bytes, shape == nil || found.shape == shape else {
            throw EngineError.badModel("\(name) is not \(shape.map { "\($0) as " } ?? "")\(bytes) bytes of \(dtype)")
        }
        return found.tensor
    }

    func bf16(_ tensor: Tensor, _ index: Int) -> Float {
        Float(bitPattern: UInt32(base.loadUnaligned(fromByteOffset: tensor.start + 2 * index, as: UInt16.self)) << 16)
    }

    /// A BF16 tensor of `count` values as fp32.
    func floats(_ name: String, _ count: Int) throws -> [Float] {
        let tensor = try tensor(name, "BF16", bytes: count * 2)
        return (0..<count).map { bf16(tensor, $0) }
    }

    func quantized(_ prefix: String, rows: Int, cols: Int) throws -> Quantized {
        Quantized(weights: try tensor(prefix + ".weight", "U32", bytes: rows * cols, shape: [rows, cols / 4]),
                  scales: try tensor(prefix + ".scales", "BF16", bytes: rows * cols / 64 * 2, shape: [rows, cols / 64]),
                  biases: try tensor(prefix + ".biases", "BF16", bytes: rows * cols / 64 * 2, shape: [rows, cols / 64]), rows: rows, cols: cols)
    }

    /// One weight of an 8-bit matrix: q * scale + bias.
    func value(_ m: Quantized, _ index: Int) -> Float {
        Float(base.load(fromByteOffset: m.weights.start + index, as: UInt8.self)) * bf16(m.scales, index / 64) + bf16(m.biases, index / 64)
    }
}
