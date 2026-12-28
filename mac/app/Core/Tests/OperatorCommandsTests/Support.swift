import Foundation
import OperatorCore
@testable import OperatorCommands

// Shorthands for the ported TypeScript tests.

func app(_ id: String, _ name: String, _ aliases: [String] = [], version: String? = nil) -> AppChoice {
    AppChoice(id: id, name: name, aliases: aliases, version: version)
}

func display(_ id: String, _ name: String, pointer: Bool? = nil, primary: Bool? = nil, builtin: Bool? = nil,
             x: Double? = nil, y: Double? = nil, width: Double? = nil, height: Double? = nil) -> DisplayChoice {
    DisplayChoice(id: id, name: name, containsPointer: pointer, primary: primary, builtin: builtin, x: x, y: y, width: width, height: height)
}

func room(_ slug: String, _ name: String, _ aliases: [String] = []) -> RoomChoice { RoomChoice(slug: slug, name: name, aliases: aliases) }

func context(_ appId: String? = nil, name: String? = nil, display: String? = nil) -> CommandContext {
    CommandContext(appId: appId, appName: name, pointerDisplayId: display)
}

/// `parseLocal(text, inventory)?.steps`.
func steps(_ text: String, _ inventory: Inventory) -> [Step]? { Grammar.parseLocal(text, inventory)?.steps }

/// `resolvePlan` that reports the error message instead of throwing.
func resolveError(_ plan: Plan?, _ inventory: Inventory, _ context: CommandContext = CommandContext()) -> String? {
    do { _ = try resolvePlan(plan, inventory, context); return nil } catch { return (error as? CommandError)?.message ?? "\(error)" }
}

func json(_ text: String) -> StoredJSON { StoredJSON.parse(text)! }

/// `validatePlan` that reports whether it threw.
func rejects(_ text: String) -> Bool { (try? validatePlan(json(text))) == nil }

extension FileManager {
    /// The folder for a check's temporary files: $TMPDIR, which `temporaryDirectory` ignores on macOS.
    /// A self-hosted CI job sets it to a folder that the job deletes (scripts/ci/prepare-runner.sh).
    var scratchDirectory: URL {
        ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? temporaryDirectory
    }
}
