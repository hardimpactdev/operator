# Idle residency backport

`mlx-swift-0.32.2-residency-refresh.patch` adapts upstream MLX PR #4633
(merge `a59cc23190f1e26fabcba8693607bb4c34b2ac2b`) to our pinned core
`1f8e74e3f12f31365464a6867c6579f0e9b29d85` in mlx-swift 0.32.2.
The pinned `NS::Error**` error interface is unchanged. No kernels change;
the pinned metallib, no-JIT patch and row-exact patch remain valid.

Upstream: https://github.com/ml-explore/mlx/pull/4633
Issue: https://github.com/ml-explore/mlx/issues/4609

A standing Metal residency request alone loses wiring after idle on the tested
M4 Max/macOS 27.2. The upstream thread renews nonempty residency sets without
GPU dispatch. The worker sets `MLX_METAL_RESIDENCY_REFRESH_INTERVAL_MS=1000`
before its first MLX use, preserving explicit environment overrides (including
`0` for a negative control). It does not change system settings.

The build preparation stamp includes this patch. A fresh dependency preparation
applies all three patches to the exact pinned source. Remove this backport when
a deliberately validated MLX release already includes the upstream fix.
