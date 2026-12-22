import Foundation

/// An allocator-wide ceiling, not a claim about physical bytes or individual tensors.
enum WiredMemoryPolicy {
    static func budget(active: Int, needed: Bool, physical: Int, recommended: Int) -> Int {
        guard needed, active > 0, physical > 0, recommended > 0 else { return 0 }
        let cap = min(physical / 3, recommended)
        // Baseline: 6.56 GB active, 7.55 GB loading peak. One GiB covers that
        // transient delta and the existing allocator cache; round to 64 MiB.
        let headroom = 1 << 30, quantum = 64 << 20
        let (total, overflow) = active.addingReportingOverflow(headroom + quantum - 1)
        return min(cap, overflow ? Int.max : total / quantum * quantum)
    }

    /// Must run before the first MLX/Metal access. Preserve explicit diagnostic overrides.
    static func configureRefresh() {
        setenv("MLX_METAL_RESIDENCY_REFRESH_INTERVAL_MS", "1000", 0)
    }
}
