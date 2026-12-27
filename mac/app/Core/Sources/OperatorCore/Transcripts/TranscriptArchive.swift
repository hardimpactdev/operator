import Foundation
import CryptoKit
import SQLite3

/// The review corpus is separate from the bounded flyout cache. SQLite reads one page or one
/// recording at a time; inserting a dictation never rewrites earlier recordings.
public final class TranscriptArchive: @unchecked Sendable {
    public struct Page: Sendable {
        public var runs: [Run]
        public var next: Int64?
    }
    public struct Entry: Identifiable, Codable, Hashable, Sendable {
        public var id: String
        public var fields: StoredJSON
        public init(id: String = UUID().uuidString, fields: StoredJSON) { self.id = id; self.fields = fields }
    }
    public struct Correction: Identifiable, Codable, Hashable, Sendable {
        public enum Stage: String, Codable, Sendable { case recognition, formatting }
        public var id: String
        public var stage: Stage
        public var target: String
        /// Explicit user action, never inferred from an untouched prediction.
        public var approvedUnchanged: Bool
        /// The recognition fault active when the user edited the spelling.
        /// Old corrections have no link and never count as spelling evidence.
        public var spellingReview: String? = nil
        public var created: String
        /// The exact input this formatting label belongs to, independent of later recognition edits.
        public var input: String?
        public var inputSource: String?
    }
    /// Where the delivered text first went wrong. A wrong recognition makes formatting wrong too,
    /// so this tells a speech error from a formatting error. Each choice appends; the last one counts.
    public struct Fault: Identifiable, Codable, Hashable, Sendable {
        public enum Source: String, Codable, CaseIterable, Sendable {
            case recognition, formatting, both, neither
            /// The stage's correction field shows only when that stage is marked wrong.
            public func isWrong(_ stage: Correction.Stage) -> Bool {
                self == .both || rawValue == stage.rawValue
            }
            /// Marking one stage wrong keeps a stage already marked wrong: recognition, then formatting, gives both.
            public static func marking(_ stage: Correction.Stage, wrong current: Source?) -> Source {
                let other: Correction.Stage = stage == .recognition ? .formatting : .recognition
                if current?.isWrong(other) == true { return .both }
                return stage == .recognition ? .recognition : .formatting
            }
        }
        public var id: String
        public var source: Source
        public var created: String
    }
    /// A correction the user made to pasted text in another app. Local evidence for Dictionary
    /// suggestions only: never a review label, and never shown as one.
    public struct ObservedEdit: Identifiable, Codable, Hashable, Sendable {
        public var id: String
        /// The recognizer's own words where they are certain, else the pasted ones.
        public var heard: String
        /// The span as Operator pasted it, before the user's edit.
        public var pasted: String
        public var edited: String
        public var app: AppRef?
        public var created: String
    }
    public struct Detail: Sendable {
        public var run: Run
        public var stages: [Entry]
        public var corrections: [Correction]
        public var faults: [Fault] = []
        public var audio: Audio
        public var fault: Fault.Source? { faults.last?.source }
    }
    public enum Audio: Equatable, Sendable {
        case available(URL), missing, incomplete, failed(String), unavailable
    }
    public let folder: URL
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(stateFolder: URL) throws {
        folder = stateFolder.appendingPathComponent("transcription-archive", isDirectory: true)
        try Self.privateDirectory(folder)
        let path = folder.appendingPathComponent("archive.sqlite").path
        if FileManager.default.fileExists(atPath: path) { try Self.rejectSymlink(URL(fileURLWithPath: path)) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw ArchiveError("Could not open the transcription archive")
        }
        chmod(path, 0o600)
        sqlite3_busy_timeout(db, 5000)
        try execute("PRAGMA journal_mode=DELETE")
        try execute("PRAGMA synchronous=FULL")
        try execute("PRAGMA secure_delete=ON")
        try execute("CREATE TABLE IF NOT EXISTS runs (sequence INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE NOT NULL, json BLOB NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS stages (sequence INTEGER PRIMARY KEY AUTOINCREMENT, run TEXT NOT NULL, id TEXT UNIQUE NOT NULL, json BLOB NOT NULL)")
        try execute("CREATE INDEX IF NOT EXISTS stages_run ON stages(run, sequence)")
        try execute("CREATE TABLE IF NOT EXISTS corrections (sequence INTEGER PRIMARY KEY AUTOINCREMENT, run TEXT NOT NULL, json BLOB NOT NULL)")
        try execute("CREATE INDEX IF NOT EXISTS corrections_run ON corrections(run, sequence)")
        try execute("CREATE TABLE IF NOT EXISTS faults (sequence INTEGER PRIMARY KEY AUTOINCREMENT, run TEXT NOT NULL, json BLOB NOT NULL)")
        try execute("CREATE INDEX IF NOT EXISTS faults_run ON faults(run, sequence)")
        try execute("CREATE TABLE IF NOT EXISTS observed_edits (sequence INTEGER PRIMARY KEY AUTOINCREMENT, run TEXT NOT NULL, json BLOB NOT NULL)")
        try execute("CREATE INDEX IF NOT EXISTS observed_edits_run ON observed_edits(run, sequence)")
        try execute("CREATE TABLE IF NOT EXISTS deleted (id TEXT PRIMARY KEY)")
        try execute("CREATE TABLE IF NOT EXISTS pending (id TEXT PRIMARY KEY, json BLOB NOT NULL)")
        try execute("CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY)")
    }
    deinit { sqlite3_close(db) }

    public static func key(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    public func recordingFolder(_ id: String) -> URL { folder.appendingPathComponent(Self.key(id), isDirectory: true) }
    private func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }; return try body()
    }
    private func statement(_ sql: String, _ strings: [String] = [], data: Data? = nil) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw failure() }
        for (index, value) in strings.enumerated() { sqlite3_bind_text(stmt, Int32(index + 1), value, -1, transient) }
        if let data { _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, Int32(strings.count + 1), $0.baseAddress, Int32(data.count), transient) } }
        return stmt
    }
    private func execute(_ sql: String, _ strings: [String] = [], data: Data? = nil) throws {
        let stmt = try statement(sql, strings, data: data); defer { sqlite3_finalize(stmt) }
        let result = sqlite3_step(stmt)
        guard result == SQLITE_DONE || result == SQLITE_ROW else { throw failure() }
    }
    private func step(_ stmt: OpaquePointer) throws -> Bool {
        let status = sqlite3_step(stmt)
        guard status == SQLITE_ROW || status == SQLITE_DONE else { throw failure() }
        return status == SQLITE_ROW
    }
    private func failure() -> ArchiveError { ArchiveError(db.map { String(cString: sqlite3_errmsg($0)) } ?? "Archive unavailable") }
    private func exists(_ sql: String, _ values: [String] = []) throws -> Bool {
        let stmt = try statement(sql, values); defer { sqlite3_finalize(stmt) }; return try step(stmt)
    }
    private func value<T: Decodable>(_ stmt: OpaquePointer, column: Int32, as: T.Type) throws -> T {
        let count = Int(sqlite3_column_bytes(stmt, column))
        guard let bytes = sqlite3_column_blob(stmt, column) else { throw ArchiveError("Missing archive data") }
        return try decoder.decode(T.self, from: Data(bytes: bytes, count: count))
    }
    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try body(); try execute("COMMIT") } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Import once, preserving unknown legacy fields and missing originals. Reopening must not
    /// resurrect deleted entries from the old newest-100 cache.
    public func migrate(_ legacy: [Run]) throws {
        try synchronized {
            guard try !exists("SELECT 1 FROM metadata WHERE key='legacy-imported'") else { return }
            try transaction {
                for run in legacy.reversed() where run.mode != .routine { try save(run) }
                try execute("INSERT INTO metadata VALUES ('legacy-imported')")
            }
        }
    }
    /// Pending entries are separate from immutable completed originals. Recovery is explicit,
    /// once at app startup, so opening another archive connection cannot interrupt a live run.
    public func begin(_ run: Run) throws {
        try synchronized {
            guard run.mode != .routine, try !isDeleted(run.id), try self.run(id: run.id) == nil else { return }
            try execute("INSERT OR REPLACE INTO pending(id,json) VALUES (?,?)", [run.id], data: encoder.encode(run))
        }
    }
    public func interrupt(_ id: String, reason: String) throws {
        try synchronized {
            let stmt = try statement("SELECT json FROM pending WHERE id=?", [id]); defer { sqlite3_finalize(stmt) }
            guard try step(stmt) else { return }
            var run = try value(stmt, column: 0, as: Run.self)
            run.extra["interrupted"] = .string(reason)
            try save(run)
        }
    }
    public func recoverInterrupted() throws {
        try synchronized {
            let stmt = try statement("SELECT id FROM pending"); defer { sqlite3_finalize(stmt) }
            var ids: [String] = []
            while try step(stmt) { ids.append(String(cString: sqlite3_column_text(stmt, 0))) }
            for id in ids { try interrupt(id, reason: "Operator stopped before a final result was saved") }
        }
    }
    public func save(_ run: Run) throws {
        try synchronized {
            guard run.mode != .routine, try !isDeleted(run.id) else { return }
            // Only delivery can change after the first save. Evidence and delivered text stay immutable.
            if var original = try self.run(id: run.id) {
                original.delivery = run.delivery
                try execute("UPDATE runs SET json=?2 WHERE id=?1", [run.id], data: encoder.encode(original))
            } else {
                try execute("INSERT INTO runs(id,json) VALUES (?,?)", [run.id], data: encoder.encode(run))
            }
            try execute("DELETE FROM pending WHERE id=?", [run.id])
        }
    }
    private func isDeleted(_ id: String) throws -> Bool { try exists("SELECT 1 FROM deleted WHERE id=?", [id]) }
    public func append(_ entry: Entry, run id: String) throws {
        try synchronized {
            guard try !isDeleted(id) else { return }
            try execute("INSERT OR IGNORE INTO stages(run,id,json) VALUES (?,?,?)", [id, entry.id], data: encoder.encode(entry))
        }
    }
    /// Keep successive evidence events in one durable commit. An invalid entry must not
    /// prevent the rest of the batch from being archived.
    func append(_ rows: [(entry: Entry, run: String)]) throws {
        try synchronized {
            if rows.count == 1 {
                try append(rows[0].entry, run: rows[0].run)
                return
            }
            do {
                try transaction {
                    for row in rows { try append(row.entry, run: row.run) }
                }
            } catch {
                var firstFailure: Error?
                for row in rows {
                    do { try append(row.entry, run: row.run) }
                    catch { firstFailure = firstFailure ?? error }
                }
                if let firstFailure { throw firstFailure }
            }
        }
    }

    public func page(before: Int64? = nil, limit: Int = 50, query: String = "") throws -> Page {
        try synchronized {
            let count = min(max(1, limit), 100)
            let stmt = try statement("SELECT sequence,json FROM runs WHERE sequence < ? ORDER BY sequence DESC", [String(before ?? Int64.max)])
            defer { sqlite3_finalize(stmt) }
            var rows: [Run] = [], last: Int64?
            // Bound both results and work, even for a search with no matches. The next cursor
            // lets the user continue searching older pages without retaining them in memory.
            var scanned = 0
            while try step(stmt) {
                let run = try value(stmt, column: 1, as: Run.self)
                last = sqlite3_column_int64(stmt, 0); scanned += 1
                if Transcripts.matches(run, query: query) { rows.append(run) }
                if rows.count == count || scanned == 500 { return Page(runs: rows, next: last) }
            }
            return Page(runs: rows, next: nil)
        }
    }
    public func run(id: String) throws -> Run? {
        try synchronized {
            let stmt = try statement("SELECT json FROM runs WHERE id=?", [id]); defer { sqlite3_finalize(stmt) }
            return try step(stmt) ? try value(stmt, column: 0, as: Run.self) : nil
        }
    }
    public func detail(_ id: String) throws -> Detail? {
        try synchronized {
            guard let run = try run(id: id) else { return nil }
            let stages: [Entry] = try rows("SELECT json FROM stages WHERE run=? ORDER BY sequence", id)
            let corrections: [Correction] = try rows("SELECT json FROM corrections WHERE run=? ORDER BY sequence", id)
            let faults: [Fault] = try rows("SELECT json FROM faults WHERE run=? ORDER BY sequence", id)
            var recording = audio(id, expected: run.extra["reviewVersion"] != nil, samples: run.extra["sampleCount"]?.number.flatMap { Int(exactly: $0) })
            if recording == .missing || recording == .incomplete,
               let failure = stages.last(where: { $0.fields.object?["stage"]?.string == "audioArchive" && $0.fields.object?["status"]?.string == "failed" }) {
                recording = .failed(failure.fields.object?["reason"]?.string ?? "Recording could not be saved")
            }
            return Detail(run: run, stages: stages, corrections: corrections, faults: faults, audio: recording)
        }
    }
    private func rows<T: Decodable>(_ sql: String, _ id: String) throws -> [T] {
        let stmt = try statement(sql, [id]); defer { sqlite3_finalize(stmt) }
        var results: [T] = []
        while try step(stmt) { results.append(try value(stmt, column: 0, as: T.self)) }
        return results
    }
    public func correct(_ id: String, stage: Correction.Stage, target: String, approvedUnchanged: Bool,
                        input: String? = nil, inputSource: String? = nil, spellingReview: String? = nil) throws {
        try synchronized {
            guard let run = try run(id: id), try !isDeleted(id) else { throw ArchiveError("This transcription was deleted") }
            if approvedUnchanged {
                let original = stage == .recognition ? run.extra["recognition"]?.string : run.text
                guard let original, original == target else { throw ArchiveError("Approval must match the unchanged original") }
            }
            if stage == .formatting, input == nil { throw ArchiveError("Choose the input for this formatting target") }
            let correction = Correction(id: UUID().uuidString, stage: stage, target: target,
                                        approvedUnchanged: approvedUnchanged,
                                        spellingReview: stage == .recognition && !approvedUnchanged ? spellingReview : nil,
                                        created: DictationRules.isoString(Date()),
                                        input: stage == .formatting ? input : nil, inputSource: stage == .formatting ? inputSource : nil)
            try execute("INSERT INTO corrections(run,json) VALUES (?,?)", [id], data: encoder.encode(correction))
        }
    }

    /// Keeps an edit the user made to a pasted span. Returns false, and stores nothing, for a missing
    /// or deleted run and for an edit that changes no word.
    @discardableResult
    public func recordObservedEdit(runId id: String, pasted: String, edited: String, app: AppRef?) throws -> Bool {
        try synchronized {
            guard let run = try run(id: id), try !isDeleted(id) else { return false }
            let change = SpokenWords.change(SpokenWords.tokens(pasted), SpokenWords.tokens(edited))
            guard !change.old.isEmpty, !change.new.isEmpty else { return false }
            let stages: [Entry] = try rows("SELECT json FROM stages WHERE run=? ORDER BY sequence", id)
            let raw = stages.compactMap { Self.cohereOutput($0) }.uniqued()
            let edit = ObservedEdit(id: UUID().uuidString,
                                    heard: SpokenWords.heard(pasted: pasted, edited: edited, in: run.text, raw: raw) ?? pasted,
                                    pasted: pasted, edited: edited, app: app ?? run.app,
                                    created: DictationRules.isoString(Date()))
            try execute("INSERT INTO observed_edits(run,json) VALUES (?,?)", [id], data: encoder.encode(edit))
            return true
        }
    }
    public func observedEdits(_ id: String) throws -> [ObservedEdit] {
        try synchronized { try rows("SELECT json FROM observed_edits WHERE run=? ORDER BY sequence", id) }
    }
    /// A completed recognition call's raw text. Other speech models and later rules do not count.
    private static func cohereOutput(_ entry: Entry) -> String? {
        guard let fields = entry.fields.object, fields["stage"]?.string == "recognition",
              (fields["status"]?.string ?? "completed") == "completed",
              (fields["model"]?.string ?? "cohere").hasPrefix("cohere") else { return nil }
        return fields["output"]?.string.flatMap { $0.isJSBlank ? nil : $0 }
    }

    /// The marks since recognition was last marked wrong, oldest first. Empty when it is not.
    func recognitionFaultIDs(_ id: String) throws -> [String] {
        try synchronized {
            let marks: [Fault] = try rows("SELECT json FROM faults WHERE run=? ORDER BY sequence DESC", id)
            return marks.prefix { $0.source.isWrong(.recognition) }.map(\.id).reversed()
        }
    }

    /// Read only the latest recognition correction per recording, and the edits observed in other
    /// apps. A new review, changed fault or deletion must also withdraw the old evidence.
    public func dictionarySuggestions(in state: DictionaryState) throws -> [DictionarySuggestion] {
        guard state.enabled else { return [] }
        let evidence: [DictionarySuggestion.Evidence] = try synchronized {
            let stmt = try statement("""
                SELECT c.json, r.json FROM corrections c
                JOIN runs r ON r.id=c.run
                JOIN faults f ON f.run=c.run AND json_extract(CAST(f.json AS TEXT), '$.id')
                    =json_extract(CAST(c.json AS TEXT), '$.spellingReview')
                WHERE c.sequence IN (
                    SELECT MAX(sequence) FROM corrections
                    WHERE json_extract(CAST(json AS TEXT), '$.stage')='recognition' GROUP BY run
                ) AND NOT EXISTS (
                    SELECT 1 FROM faults later WHERE later.run=c.run AND later.sequence>=f.sequence
                    AND json_extract(CAST(later.json AS TEXT), '$.source') NOT IN ('recognition', 'both')
                )
                AND NOT EXISTS (SELECT 1 FROM deleted WHERE id=c.run)
                """)
            defer { sqlite3_finalize(stmt) }
            var result: [DictionarySuggestion.Evidence] = []
            while try step(stmt) {
                let correction = try value(stmt, column: 0, as: Correction.self)
                let run = try value(stmt, column: 1, as: Run.self)
                guard !correction.approvedUnchanged, let original = run.extra["recognition"]?.string,
                      run.extra["interrupted"] == nil else { continue }
                result.append(.init(run: run.id, app: run.app, original: original, corrected: correction.target))
            }
            return try result + observedEvidence()
        }
        let proposals = DictionarySuggestion.proposals(evidence, in: state)
        return try synchronized {
            try proposals.filter { try !exists("SELECT 1 FROM metadata WHERE key=?", ["dismissed:" + $0.id]) }
        }
    }

    /// Newest first: a later edit of the same words in one recording replaces an earlier one.
    /// Marking the transcription correct withdraws its edits.
    private func observedEvidence() throws -> [DictionarySuggestion.Evidence] {
        let stmt = try statement("""
            SELECT o.json, r.json FROM observed_edits o JOIN runs r ON r.id=o.run
            WHERE NOT EXISTS (SELECT 1 FROM deleted WHERE id=o.run)
            AND IFNULL((SELECT json_extract(CAST(f.json AS TEXT), '$.source') FROM faults f
                        WHERE f.run=o.run ORDER BY f.sequence DESC LIMIT 1), '') <> 'neither'
            ORDER BY o.sequence DESC
            """)
        defer { sqlite3_finalize(stmt) }
        var result: [DictionarySuggestion.Evidence] = []
        while try step(stmt) {
            let edit = try value(stmt, column: 0, as: ObservedEdit.self)
            let run = try value(stmt, column: 1, as: Run.self)
            guard run.extra["interrupted"] == nil else { continue }
            result.append(.init(run: run.id, app: edit.app, original: edit.heard, corrected: edit.edited,
                                observed: .init(pasted: edit.pasted, delivered: run.text)))
        }
        return result
    }

    public func dismiss(_ suggestion: DictionarySuggestion) throws {
        try synchronized {
            try execute("INSERT OR IGNORE INTO metadata VALUES (?)", ["dismissed:" + suggestion.id])
        }
    }

    /// The current mark of each run that has one, for list rows. One query per call.
    public func faults(_ ids: [String]) throws -> [String: Fault.Source] {
        try synchronized {
            guard !ids.isEmpty else { return [:] }
            let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let stmt = try statement("SELECT run,json FROM faults WHERE run IN (\(marks)) ORDER BY sequence", ids)
            defer { sqlite3_finalize(stmt) }
            var result: [String: Fault.Source] = [:]
            while try step(stmt) {
                result[String(cString: sqlite3_column_text(stmt, 0))] = try value(stmt, column: 1, as: Fault.self).source
            }
            return result
        }
    }
    public func markFault(_ id: String, source: Fault.Source) throws {
        try synchronized {
            guard try run(id: id) != nil, try !isDeleted(id) else { throw ArchiveError("This transcription was deleted") }
            let fault = Fault(id: UUID().uuidString, source: source, created: DictationRules.isoString(Date()))
            try execute("INSERT INTO faults(run,json) VALUES (?,?)", [id], data: encoder.encode(fault))
        }
    }
    public func delete(_ id: String) throws {
        try synchronized {
            let dir = recordingFolder(id)
            try Self.privateDirectory(dir)
            // A writer still finishing after paste must not recreate deleted audio.
            let marker = dir.appendingPathComponent("deleted")
            let fd = open(marker.path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw ArchiveError("Could not mark recording for deletion") }
            close(fd)
            try execute("INSERT OR IGNORE INTO deleted VALUES (?)", [id])
            for name in ["audio.wav", "audio.partial", "error.txt"] {
                let file = dir.appendingPathComponent(name)
                if unlink(file.path) != 0, errno != ENOENT { throw ArchiveError("Could not delete recording: \(String(cString: strerror(errno)))") }
            }
            try transaction {
                for table in ["stages", "corrections", "faults", "observed_edits"] { try execute("DELETE FROM \(table) WHERE run=?", [id]) }
                try execute("DELETE FROM pending WHERE id=?", [id])
                try execute("DELETE FROM runs WHERE id=?", [id])
            }
        }
    }
    public func audio(_ id: String, expected: Bool = true, samples: Int? = nil) -> Audio {
        if let samples, samples < 0 || samples > (Int(UInt32.max) - 36) / 2 { return .failed("Invalid recording sample count") }
        let dir = recordingFolder(id)
        do {
            try Self.rejectSymlink(folder); try Self.rejectSymlink(dir)
            let error = dir.appendingPathComponent("error.txt")
            if FileManager.default.fileExists(atPath: error.path) {
                try Self.rejectSymlink(error)
                return .failed((try? String(contentsOf: error, encoding: .utf8)) ?? "Recording could not be saved")
            }
            let file = dir.appendingPathComponent("audio.wav")
            let partial = dir.appendingPathComponent("audio.partial")
            // A helper can exit after writing every sample but before patching the WAV header.
            // Recover only with the exact stopped sample count; never bless a truncated capture.
            if !FileManager.default.fileExists(atPath: file.path), let samples, samples > 0,
               samples <= (Int(UInt32.max) - 36) / 2,
               !FileManager.default.fileExists(atPath: dir.appendingPathComponent("deleted").path),
               (try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 44 + samples * 2 {
                try Self.rejectSymlink(partial)
                let fd = open(partial.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
                if fd >= 0 {
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    var bytes = UInt32(samples * 2).littleEndian
                    var size = UInt32(samples * 2 + 36).littleEndian
                    try handle.seek(toOffset: 4)
                    try withUnsafeBytes(of: &size) { try handle.write(contentsOf: Data($0)) }
                    try handle.seek(toOffset: 40)
                    try withUnsafeBytes(of: &bytes) { try handle.write(contentsOf: Data($0)) }
                    try handle.synchronize(); try handle.close()
                    _ = rename(partial.path, file.path)
                }
            }
            if FileManager.default.fileExists(atPath: file.path) {
                try Self.rejectSymlink(file)
                let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
                let header = try handle.read(upToCount: 44) ?? Data()
                func u32(_ offset: Int) -> Int { (0..<4).reduce(0) { $0 | (Int(header[offset + $1]) << (8 * $1)) } }
                guard header.count == 44, String(decoding: header[0..<4], as: UTF8.self) == "RIFF",
                      String(decoding: header[8..<12], as: UTF8.self) == "WAVE",
                      String(decoding: header[36..<40], as: UTF8.self) == "data",
                      u32(24) == 16000, u32(40) == size - 44, size > 44,
                      samples == nil || size == 44 + samples! * 2 else { return .failed("Recording is empty or damaged") }
                return .available(file)
            }
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("audio.partial").path) { return .incomplete }
            return expected ? .missing : .unavailable
        } catch { return .failed("Recording path is not safe") }
    }
    static func rejectSymlink(_ url: URL) throws {
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { throw ArchiveError("Archive path is a symbolic link") }
    }
    static func privateDirectory(_ url: URL) throws {
        try rejectSymlink(url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(url.path, 0o700) == 0 else { throw ArchiveError("Could not protect archive folder") }
    }
}

public struct ArchiveError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

private extension Run {
    var app: AppRef? { appId.flatMap { $0.isEmpty ? nil : AppRef(id: $0, name: appName ?? $0) } }
}
