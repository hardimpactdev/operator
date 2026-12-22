import Foundation
import Metal
import Cmlx
import MLX

/// Keeps the loaded MLX stack resident within a bounded allocator budget. The budget covers allocator allocations, not named weights.
/// Call only on the worker's serial MLX queue. No periodic GPU work.
final class WiredBudget {
    private var applied = 0
    private var lastDiagnostic = ""
    func update(needed: Bool) {
        let device = MTLCreateSystemDefaultDevice()
        let active = Memory.activeMemory
        let requested = WiredMemoryPolicy.budget(active: active, needed: needed,
            physical: Int(ProcessInfo.processInfo.physicalMemory),
            recommended: Int(device?.recommendedMaxWorkingSetSize ?? 0))
        let supported = device?.supportsFamily(.metal3) == true
        let target = supported ? requested : 0
        var status = supported ? (target == 0 ? "off" : "budget-applied") : "unsupported"
        if target != applied {
            do {
                var previous = 0
                let code = try withError { mlx_set_wired_limit(&previous, target) }
                if code == 0 { applied = target } else { status = "refused" }
            } catch { status = "refused" }
        }
        // An accepted budget is not a measurement of physically wired bytes.
        let fields: [String: Any] = ["kind":"wiredMemory", "status":status,
            "requestedBudget":requested, "appliedBudget":applied,
            "physicalWiredBytes":NSNull(), "activeBytes":active,
            "coversActiveBytes":needed && applied >= active && active > 0,
            "refreshIntervalMs":Int(ProcessInfo.processInfo.environment["MLX_METAL_RESIDENCY_REFRESH_INTERVAL_MS"] ?? "0") ?? 0]
        if let data = try? JSONSerialization.data(withJSONObject: fields, options:.sortedKeys),
           let value = String(data:data,encoding:.utf8), value != lastDiagnostic {
            lastDiagnostic = value
            try? FileHandle.standardError.write(contentsOf: Data((value + "\n").utf8))
        }
    }
    deinit {
        if applied != 0 { var previous = 0; _ = try? withError { mlx_set_wired_limit(&previous, 0) } }
    }
}
