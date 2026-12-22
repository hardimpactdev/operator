import Foundation

@main struct WiredMemoryPolicyTests {
    static func main() {
        let gib = 1 << 30
        func budget(_ active: Int, needed: Bool = true, physical: Int = 24 << 30,
                    recommended: Int = 16 << 30) -> Int {
            WiredMemoryPolicy.budget(active: active, needed: needed,
                                     physical: physical, recommended: recommended)
        }
        precondition(budget(0) == 0)
        precondition(budget(-1) == 0)
        precondition(budget(6 * gib, needed: false) == 0)
        precondition(budget(6 * gib) == 7 * gib)
        precondition(budget(10 * gib) == 8 * gib)
        precondition(budget(6 * gib, recommended: 4 * gib) == 4 * gib)
        precondition(budget(Int.max) == 8 * gib)
        precondition(budget(1, physical: 0) == 0)
        precondition(budget(1, recommended: 0) == 0)
        precondition(budget(6_560_212_092) == 7_650_410_496)
        precondition(budget(2_512_530_848) == 3_623_878_656)
        precondition(budget(1, physical: 99) == 33) // cap need not be a whole 64 MiB
        let key = "MLX_METAL_RESIDENCY_REFRESH_INTERVAL_MS"
        let old = getenv(key).map { String(cString: $0) }
        defer {
            if let old { setenv(key, old, 1) } else { unsetenv(key) }
        }
        unsetenv(key)
        WiredMemoryPolicy.configureRefresh()
        precondition(String(cString: getenv(key)) == "1000")
        setenv(key, "0", 1)
        WiredMemoryPolicy.configureRefresh()
        precondition(String(cString: getenv(key)) == "0") // negative control remains possible
        setenv(key, "250", 1)
        WiredMemoryPolicy.configureRefresh()
        precondition(String(cString: getenv(key)) == "250")
        print("PASS: inactive/empty, measured stacks, rounding, OS/machine caps, overflow, default refresh and explicit overrides")
    }
}
