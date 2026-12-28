import Foundation

extension FileManager {
    /// The folder for a check's temporary files: $TMPDIR, which `temporaryDirectory` ignores on macOS.
    /// A self-hosted CI job sets it to a folder that the job deletes (scripts/ci/prepare-runner.sh).
    var scratchDirectory: URL {
        ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? temporaryDirectory
    }
}
