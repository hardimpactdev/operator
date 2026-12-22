// swift-tools-version: 6.0
// operator-stt: Operator's Swift speech worker. Build with scripts/build-whisper.sh, which
// prepares .deps/mlx-swift (mlx-swift 0.32.2 with patches/mlx-swift-0.32.2-nojit.patch) and
// checks that its MLX core version equals the mlx-metal wheel whose mlx.metallib it ships.
import PackageDescription

let package = Package(
    name: "OperatorWhisper",
    platforms: [.macOS("27.0")],
    products: [.executable(name: "operator-stt", targets: ["OperatorWhisper"])],
    dependencies: [.package(path: ".deps/mlx-swift")],
    targets: [
        .executableTarget(
            name: "OperatorWhisper",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                "CohereMetal",
                "Gemma4Metal",
            ]
        ),
        // Cohere Transcribe 2 Full on Metal kernels, without MLX (opt-in). scripts/build-whisper.sh compiles
        // Kernels.metal to cohere-kernels.metallib.
        .target(name: "CohereMetal", exclude: ["Kernels.metal", "LICENSE-cohere-metal", "README.md"]),
        // Gemma 4 E4B (4-bit) cleanup on Metal kernels, without MLX (opt-in). scripts/build-whisper.sh compiles
        // Kernels.metal to gemma-kernels.metallib. It reads safetensors with CohereMetal's checked reader.
        .target(name: "Gemma4Metal", dependencies: ["CohereMetal"],
                exclude: ["Kernels.metal", "Norm.metal", "Attention.metal", "Shared.h", "README.md"]),
        .testTarget(name: "CommandPrintTests", dependencies: ["OperatorWhisper"]),
    ],
    swiftLanguageModes: [.v5]
)
