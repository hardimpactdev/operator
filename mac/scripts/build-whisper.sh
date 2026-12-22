#!/usr/bin/env bash
# Build operator-stt, Operator's speech worker, and place it with mlx.metallib in src-tauri/binaries,
# next to operator-native. Runs as part of `bun run native:build`. With Xcode's Metal compiler it
# also builds cohere-kernels.metallib and gemma-kernels.metallib, the kernels of the opt-in Metal
# engines for Cohere Transcribe (whisper/Sources/CohereMetal) and Gemma 4 E4B
# (whisper/Sources/Gemma4Metal). Without the compiler the worker has no such files and stays on MLX.
#
#   scripts/build-whisper.sh           build and place
#   scripts/build-whisper.sh --deps    only prepare whisper/.deps and check versions
#
# Without Xcode there is no Metal compiler, so MLX's kernels come from the prebuilt mlx.metallib
# in the official mlx-metal wheel on PyPI (pinned URL and SHA-256, cached in whisper/.deps). They
# must be built from the same MLX source as mlx-swift's C++ code: this script stops if the
# versions differ, or if the metallib is not the wheel's own file.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/product-identity.sh"
cd "$(dirname "$0")/.."
source scripts/vm-build-cleanup.sh
trap 'vm_build_cleanup "$?" "$PWD/build/helper-whisper"' EXIT

MLX_SWIFT_VERSION=0.32.2
MLX_SWIFT_COMMIT=2b5e8775270c2047f51f05cb3d87cdeea9a125e3
# nojit: every kernel from the prebuilt metallib. row-exact: a switch that makes small quantized
# matrix products compute each row as alone (speculative decoding in LM/Speculative.swift).
# residency-refresh: upstream #4633 keeps wired allocations resident during idle without GPU work.
PATCHES=(
  whisper/patches/mlx-swift-$MLX_SWIFT_VERSION-nojit.patch
  whisper/patches/mlx-swift-$MLX_SWIFT_VERSION-row-exact.patch
  whisper/patches/mlx-swift-$MLX_SWIFT_VERSION-residency-refresh.patch
  whisper/patches/mlx-swift-$MLX_SWIFT_VERSION-oslog-availability.patch
)
SOURCE=whisper/.deps/mlx-swift
# The mlx-metal wheel with the same MLX version. macosx_26_0 is the newest build (Metal 4).
MLX_METAL_WHEEL=mlx_metal-0.32.2-py3-none-macosx_26_0_arm64.whl
MLX_METAL_URL=https://files.pythonhosted.org/packages/dd/cd/4e50bf325100e7165e13d025f264362bf0009196269f9eaf87f2c6e738a2/$MLX_METAL_WHEEL
MLX_METAL_SHA256=e6abeac9ac5265830c9c1541b6f96e9be37a85c2446763a46ad466c63a3837ab
METAL_DIR=whisper/.deps/mlx-metal

fail() { printf '\nFAILED: %s\n' "$*" >&2; exit 1; }

# 1. mlx-swift, patched to take every kernel from the prebuilt metallib (no JIT: the first
#    launch after an install does not compile kernels), to skip the .metal sources, and with
#    the row-exact switch.
stamp="$MLX_SWIFT_COMMIT $(shasum -a 256 "${PATCHES[@]}" | cut -d' ' -f1 | tr '\n' ' ')"
if [[ ! -f $SOURCE/.operator-prepared || $(cat "$SOURCE/.operator-prepared") != "$stamp" ]]; then
  echo "Preparing mlx-swift $MLX_SWIFT_VERSION in $SOURCE"
  rm -rf "$SOURCE"
  mkdir -p "$(dirname "$SOURCE")"
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$MLX_SWIFT_VERSION" --recurse-submodules --shallow-submodules \
    https://github.com/ml-explore/mlx-swift.git "$SOURCE"
  [[ $(git -C "$SOURCE" rev-parse HEAD) == "$MLX_SWIFT_COMMIT" ]] \
    || fail "mlx-swift $MLX_SWIFT_VERSION is not commit $MLX_SWIFT_COMMIT"
  for patch in "${PATCHES[@]}"; do git -C "$SOURCE" apply "$PWD/$patch"; done
  echo "$stamp" > "$SOURCE/.operator-prepared"
fi

# 2. mlx.metallib from the pinned wheel, downloaded once and checked against its SHA-256.
mkdir -p "$METAL_DIR"
wheel=$METAL_DIR/$MLX_METAL_WHEEL
if [[ ! -f $wheel || $(shasum -a 256 "$wheel" | cut -d' ' -f1) != "$MLX_METAL_SHA256" ]]; then
  echo "Downloading $MLX_METAL_WHEEL"
  curl --fail --location --silent --show-error --retry 3 -o "$wheel.part" "$MLX_METAL_URL"
  [[ $(shasum -a 256 "$wheel.part" | cut -d' ' -f1) == "$MLX_METAL_SHA256" ]] \
    || { rm -f "$wheel.part"; fail "$MLX_METAL_WHEEL does not match its pinned SHA-256"; }
  mv "$wheel.part" "$wheel"
fi
METALLIB=$METAL_DIR/mlx.metallib
record=$(unzip -Z1 "$wheel" | grep -E '^mlx_metal-[^/]+\.dist-info/RECORD$' | head -1)
[[ -n $record ]] || fail "$MLX_METAL_WHEEL has no RECORD"
expected=$(unzip -p "$wheel" "$record" | awk -F, '$1 == "mlx/lib/mlx.metallib" {sub(/^sha256=/, "", $2); print $2}')
# RECORD's form: urlsafe base64 of the SHA-256, without padding.
digest() { openssl dgst -sha256 -binary "$1" | base64 | tr '+/' '-_' | tr -d '='; }
if [[ ! -f $METALLIB || $(digest "$METALLIB") != "$expected" ]]; then
  unzip -p "$wheel" mlx/lib/mlx.metallib > "$METALLIB.part"
  mv "$METALLIB.part" "$METALLIB"
fi

# 3. Version lock: mlx-swift's MLX core == the mlx-metal wheel == the metallib's bytes.
version_h=$SOURCE/Source/Cmlx/mlx/mlx/version.h
core=$(awk '/#define MLX_VERSION_(MAJOR|MINOR|PATCH) /{v = v (v ? "." : "") $3} END {print v}' "$version_h")
wheel_version=${record#mlx_metal-}
wheel_version=${wheel_version%.dist-info/RECORD}
if [[ $core != "$wheel_version" ]]; then
  fail "MLX version mismatch: mlx-swift $MLX_SWIFT_VERSION has MLX core $core, but the pinned mlx-metal wheel is $wheel_version.
The metallib's kernels must come from the same MLX version. Upgrade both together
(MLX_SWIFT_VERSION/COMMIT and MLX_METAL_WHEEL/URL/SHA256 in this script)."
fi
[[ -n $expected && $expected == "$(digest "$METALLIB")" ]] || fail "$METALLIB does not match the mlx-metal $wheel_version wheel's RECORD"
echo "MLX $core: mlx-swift $MLX_SWIFT_VERSION and mlx-metal $wheel_version match"
[[ ${1:-} == --deps ]] && exit 0

# 4. Build. The default build system tries to compile .metal files and needs Xcode; the
#    native one does not (it prints a deprecation warning).
swift build --package-path whisper --scratch-path "$PWD/build/helper-whisper" -c release --build-system native --product operator-stt
bin=$(swift build --package-path whisper --scratch-path "$PWD/build/helper-whisper" -c release --build-system native --show-bin-path)

# 5. Place next to operator-native. Only copy the 180 MB metallib when it changed.
mkdir -p src-tauri/binaries
chmod -R u+w src-tauri/binaries
cp "$bin/operator-stt" src-tauri/binaries/operator-stt
# Do not leave a retired executable in an incremental build.
rm -f src-tauri/binaries/operator-whisper
if ! cmp -s "$METALLIB" src-tauri/binaries/mlx.metallib; then
  cp "$METALLIB" src-tauri/binaries/mlx.metallib
fi
chmod u+w src-tauri/binaries/mlx.metallib

# 6. The Metal engines' kernels, when this Mac can compile them. Each engine has one Kernels.metal;
#    Gemma's includes the other files of its folder.
if xcrun -sdk macosx metal --version >/dev/null 2>&1; then
  for engine in cohere:CohereMetal gemma:Gemma4Metal; do
    kernels=build/helper-whisper/${engine%%:*}-kernels.metallib
    folder=whisper/Sources/${engine##*:}
    stale=1
    if [[ -s $kernels ]]; then stale=$(find "$folder" \( -name '*.metal' -o -name '*.h' \) -newer "$kernels" | wc -l | tr -d ' '); fi
    if [[ $stale != 0 ]]; then
      xcrun -sdk macosx metal -c -std=metal4.0 -ffast-math -O2 -mmacosx-version-min=26.0 -o "${kernels%.metallib}.air" "$folder/Kernels.metal"
      xcrun -sdk macosx metallib -o "$kernels" "${kernels%.metallib}.air"
    fi
    cmp -s "$kernels" "src-tauri/binaries/${kernels##*/}" || cp "$kernels" "src-tauri/binaries/${kernels##*/}"
  done
else
  rm -f src-tauri/binaries/cohere-kernels.metallib src-tauri/binaries/gemma-kernels.metallib
  echo "No Metal compiler (it comes with Xcode): built without cohere-kernels.metallib and gemma-kernels.metallib. Cohere Transcribe and Gemma run on MLX."
fi
if [[ -z ${OPERATOR_SKIP_ADHOC_CODESIGN:-} ]]; then
  codesign --force --sign - --identifier "$OPERATOR_BUNDLE_ID.whisper" src-tauri/binaries/operator-stt
fi
echo "Built src-tauri/binaries/operator-stt with mlx.metallib (MLX $core)"
