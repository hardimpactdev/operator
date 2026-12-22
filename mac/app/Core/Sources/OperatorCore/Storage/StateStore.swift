import Foundation

/// The files in Operator's state folder (`~/Library/Application Support/com.nckrtl.operator/state/`).
public enum StateFile: String, Sendable, CaseIterable {
    case settings = "settings.json"
    case dictionary = "dictionary.json"
    case runs = "runs.json"
    case commands = "commands.json"
}

/// Reads and writes the state files: JSON, written atomically (a temporary file renamed over the
/// old one), readable only by the user (folder 0700, files 0600).
public struct StateStore: Sendable {
    public let folder: URL

    public init(folder: URL) { self.folder = folder }

    /// `~/Library/Application Support/<bundle id>/state`.
    public static func folder(home: URL, bundleID: String) -> URL {
        home.appending(path: "Library/Application Support/\(bundleID)/state", directoryHint: .isDirectory)
    }

    public func url(_ file: StateFile) -> URL { folder.appending(path: file.rawValue, directoryHint: .notDirectory) }

    public func exists(_ file: StateFile) -> Bool { FileManager.default.fileExists(atPath: url(file).path) }

    /// The file's bytes, or nil when it does not exist.
    public func data(_ file: StateFile) throws -> Data? {
        do { return try Data(contentsOf: url(file)) } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    /// The decoded file; nil when it does not exist. Throws when it cannot be read or decoded.
    public func read<T: Decodable>(_ type: T.Type, from file: StateFile) throws -> T? {
        guard let data = try data(file) else { return nil }
        return try JSONDecoder().decode(T.self, from: data)
    }

    public func write<T: Encodable>(_ value: T, to file: StateFile) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try write(data: encoder.encode(value), to: file)
    }

    public func write(data: Data, to file: StateFile) throws {
        try makeFolder()
        let target = url(file)
        let temporary = folder.appending(path: ".\(file.rawValue).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw StateStoreError.posix("open", temporary.path, errno) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard rename(temporary.path, target.path) == 0 else { throw StateStoreError.posix("rename", target.path, errno) }
        } catch {
            unlink(temporary.path)
            throw error
        }
    }

    public func remove(_ file: StateFile) throws {
        if unlink(url(file).path) != 0, errno != ENOENT { throw StateStoreError.posix("unlink", url(file).path, errno) }
    }

    private func makeFolder() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    // MARK: The app's state, with defaults for a missing or damaged file

    public func settings() -> Settings { (try? read(Settings.self, from: .settings)) ?? Settings() }
    public func save(_ settings: Settings) throws { try write(settings, to: .settings) }

    public func dictionary() -> DictionaryState { (try? read(DictionaryState.self, from: .dictionary)) ?? DictionaryState() }
    public func save(_ dictionary: DictionaryState) throws { try write(dictionary, to: .dictionary) }

    /// Stored runs: invalid entries are left out, at most `Transcripts.limit`.
    public func runs() -> [Run] { Transcripts.runs(from: try? read(StoredJSON.self, from: .runs)) }
    /// Stores the runs that may be kept and returns them.
    @discardableResult
    public func save(runs: [Run]) throws -> [Run] {
        let kept = Transcripts.kept(runs)
        try write(StoredJSON.array(kept.map(\.stored)), to: .runs)
        return kept
    }

    public func commands() -> CommandsState? { try? read(CommandsState.self, from: .commands) }
    public func save(_ commands: CommandsState) throws { try write(commands, to: .commands) }
}

public enum StateStoreError: Error, Sendable, CustomStringConvertible {
    case posix(String, String, Int32)

    public var description: String {
        switch self {
        case .posix(let call, let path, let code): "\(call) \(path): \(String(cString: strerror(code)))"
        }
    }
}
