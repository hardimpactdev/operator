import Foundation
import OperatorCore

/// Rooms, a separate app, switches the Mac between projects (port of `src-tauri/src/rooms.rs`'s
/// rules). A `switch_room` step passes the spoken room words to Rooms' CLI unchanged
/// (`rooms switch <words> --json`, a fixed program and arguments, never a shell) and returns
/// Rooms' verified, versioned result.
public enum Rooms {
    /// A switch places every window and may show a T3 thread (up to 20 s on its own).
    public static let switchTimeout: Double = 60
    public static let listTimeout: Double = 5

    /// Rooms' answer: `{ "version": 1, "status": "completed" | "partial" | "failed", "message", … }`.
    public static func parseResult(stdout: String, stderr: String) throws -> StoredJSON {
        guard let result = StoredJSON.parse(stdout.jsTrimmed) else {
            let detail = stderr.jsTrimmed.isEmpty ? stdout.jsTrimmed : stderr.jsTrimmed
            throw CommandError("Rooms: \(String(detail.prefix(400)))")
        }
        guard result["version"]?.number == 1 else { throw CommandError("Rooms answered with an unknown result version; update Operator or Rooms") }
        guard ["completed", "partial", "failed"].contains(result["status"]?.string ?? ""), result["message"]?.string != nil else {
            throw CommandError("Rooms gave an unreadable result")
        }
        return result
    }

    /// Rooms' rooms for matching (`rooms list --json`: slug, name, aliases); empty when it does not answer.
    public static func parseList(_ stdout: String) -> [RoomChoice] {
        (StoredJSON.parse(stdout.jsTrimmed)?.array ?? []).compactMap { room in
            guard let slug = room["slug"]?.string, let name = room["name"]?.string else { return nil }
            return RoomChoice(slug: slug, name: name, aliases: (room["aliases"]?.array ?? []).compactMap(\.string))
        }
    }

    /// A room switch's step outcome: completed is success; partial and failed stop the command.
    static func outcome(_ result: StoredJSON) -> Outcome {
        let status = result["status"]?.string ?? "failed"
        return Outcome(status: status == "completed" ? .success : status == "partial" ? .partial : .failed, code: "room_\(status)",
                       message: result["message"]?.string ?? "", evidence: result)
    }
}

/// Built-in aliases by bundle ID (`src-tauri/src/app_aliases.json`): routing hints, never
/// transcript replacements.
public enum AppAliases {
    public static let builtIn: [String: [String]] = [
        "com.t3tools.t3code": ["T3", "D3", "T3 Code", "D3 Code"],
        "com.nckrtl.conn": ["T3", "D3", "T3 Code", "D3 Code"],
    ]

    public static func aliases(_ appId: String) -> [String] { builtIn[appId] ?? [] }
}
