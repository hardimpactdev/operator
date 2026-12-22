import Foundation
import OperatorCore

/// The command history's rules (port of `src/routines/history.ts`): 100 runs and 2 MB at most,
/// common credentials masked, oversized diagnostics shortened.
public enum CommandHistory {
    public static let storageKey = "operator.commandHistory.v1"
    public static let limit = 100
    static let maxBytes = 2_000_000
    static let maxRunBytes = 250_000

    /// Stored runs, newest first; entries that are not runs are left out.
    public static func read(_ json: StoredJSON?) -> [CommandRun] {
        Array((json?.array ?? []).compactMap(CommandRun.init(json:)).prefix(limit))
    }

    /// What `writeHistory` stores: sanitized, each run within 250 KB, the list within 2 MB.
    /// Throws when the runs given cannot be kept at all.
    public static func kept(_ runs: [CommandRun]) throws -> StoredJSON {
        var kept = (sanitize(.array(runs.prefix(limit).map(\.json))).array ?? []).map { run -> StoredJSON in
            guard run.compact.utf8.count > maxRunBytes, var object = run.object else { return run }
            // A single pathological diagnostic cannot exceed the total retention budget.
            object["decisions"] = .array([DecisionRecord(purpose: "retention", engine: "local", version: "1", milliseconds: 0, input: .null,
                                                         reason: "Oversized decision details omitted (250 KB per run limit)").json])
            object["steps"] = .array(Array((object["steps"]?.array ?? []).prefix(6)))
            return .object(object)
        }
        while !kept.isEmpty, StoredJSON.array(kept).compact.utf8.count > maxBytes { kept.removeLast() }
        if !runs.isEmpty && kept.isEmpty { throw CommandError("History entry exceeded retention limit") }
        return .array(kept)
    }

    private static let bearer = JSRegex(#"\b(?:Bearer\s+)[\w.\-+/=]+"#, ignoreCase: true)
    private static let assignment = JSRegex(#"\b(api[_ -]?key|password|secret|access[_ -]?token|authorization)\s*[:=]\s*[^\s,;]+"#, ignoreCase: true)
    private static let secretKey = JSRegex(#"\bsk-[\w-]{12,}\b"#)
    private static let secretField = JSRegex(#"^(?:api.?key|password|secret|access.?token|refresh.?token|authorization|screenshot|html)$"#, ignoreCase: true)

    /// Best-effort secret masking, not a guarantee that arbitrary dictated secrets can be identified.
    public static func sanitize(_ value: StoredJSON, depth: Int = 0) -> StoredJSON {
        if depth > 10 { return .string("[depth limit]") }
        switch value {
        case .string(let text):
            var masked = text.jsLength > 12000 ? text.utf16Slice(0, 12000) : text
            masked = bearer.replace(masked, with: "Bearer [redacted]")
            masked = assignment.replace(masked, with: "$1=[redacted]")
            masked = secretKey.replace(masked, with: "[redacted]")
            return .string(masked)
        case .array(let items):
            return .array(items.prefix(260).map { sanitize($0, depth: depth + 1) })
        case .object(let object):
            var result: [String: StoredJSON] = [:]
            for key in object.keys.sorted().prefix(260) {
                result[key] = secretField.test(key) ? .string("[redacted]") : sanitize(object[key]!, depth: depth + 1)
            }
            return .object(result)
        default:
            return value
        }
    }

    /// Model calls in a run. Records from before 2026-09-30 may name the removed Laya (local) and
    /// Jev (remote) command routers.
    public static func invocationCounts(_ run: CommandRun) -> (inferenceAttempts: Int, remoteAttempts: Int, localAttempts: Int) {
        let invocations = run.decisions.filter { $0.invocation == true }
        return (invocations.count, invocations.filter { ["llm", "jev"].contains($0.engine) }.count, invocations.filter { $0.engine == "laya" }.count)
    }

    /// The diagnostic log (Copy diagnostic log): the sanitized run with its model call counts.
    public static func diagnostic(_ run: CommandRun) -> String {
        var object = run.json.object ?? [:]
        let counts = invocationCounts(run)
        object["counts"] = .object(["inferenceAttempts": .int(Int64(counts.inferenceAttempts)),
                                    "remoteAttempts": .int(Int64(counts.remoteAttempts)), "localAttempts": .int(Int64(counts.localAttempts))])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(sanitize(.object(object))), as: UTF8.self)) ?? "{}"
    }

    static func date(_ iso: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: iso) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: iso)
    }
}
