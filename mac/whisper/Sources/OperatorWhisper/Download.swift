import CryptoKit
import Darwin
import Foundation

/// One pinned file of a model: its size, SHA-256 and the Hugging Face cache blob name (the LFS
/// SHA-256 for weights, the git blob SHA-1 for small files).
struct ModelFile: Decodable, Equatable {
    let path: String
    let size: Int64
    let sha256: String
    let blob: String
}

/// A pinned model revision and the files Operator needs from it (`whisper/Resources/models.json`).
struct ModelRepo: Decodable {
    /// Operator's key: "whisper-turbo", "qwen35-4b", …
    let key: String
    let name: String
    /// "speech" or "cleanup".
    let role: String
    /// The Hugging Face repo, "mlx-community/whisper-large-v3-turbo-asr-fp16".
    let repo: String
    let revision: String
    let files: [ModelFile]
    /// False: Hugging Face only (a model not yet on Operator's download server).
    let mirror: Bool?
    /// One fixed address for a model not on Hugging Face (one of Operator's own conversions on Operator's
    /// download server): each file is `<url>/<path>`, from there only.
    /// `revision` is then a name.
    let url: String?

    /// The servers to download from, in order.
    var sources: [DownloadSource] {
        if let url { return [DownloadSource(kind: .direct, base: DownloadSource.trimmed(url))] }
        return mirror == false ? DownloadSource.configured().filter { $0.kind == .hub } : DownloadSource.configured()
    }
    /// How messages name it: "speech model" or "cleanup model".
    var noun: String { role == "speech" ? "speech model" : "cleanup model" }
    var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }

    /// `<data>/models/huggingface/hub/models--<org>--<name>`: Hugging Face's cache layout, which
    /// the former Python worker filled, so existing installs download nothing.
    func cache(data: URL) -> URL {
        data.appendingPathComponent("models/huggingface/hub")
            .appendingPathComponent("models--" + repo.replacingOccurrences(of: "/", with: "--"))
    }

    /// A snapshot folder with every file: the pinned revision, else refs/main's, else the newest.
    func completeSnapshot(data: URL) -> URL? {
        let root = cache(data: data)
        let snapshots = root.appendingPathComponent("snapshots")
        func complete(_ dir: URL) -> Bool {
            files.allSatisfy { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.path).path) }
        }
        var candidates = [snapshots.appendingPathComponent(revision)]
        // refs/main holds a commit hash; anything else (a path) is ignored.
        if let ref = try? String(contentsOf: root.appendingPathComponent("refs/main"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty, ref.allSatisfy(\.isHexDigit) {
            candidates.append(snapshots.appendingPathComponent(ref))
        }
        if let dir = candidates.first(where: complete) { return dir }
        let all = (try? FileManager.default.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let dated = all.filter(complete).map { url in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        return dated.max { $0.1 < $1.1 }?.0
    }

    /// `models/<repo>/<revision>/<path>`: where Operator's download server keeps a file. It mirrors
    /// Hugging Face's names, so one bucket can hold every pinned revision side by side.
    func mirrorPath(_ file: ModelFile) -> String {
        (["models"] + repo.split(separator: "/").map(String.init) + [revision] + file.path.split(separator: "/").map(String.init))
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? $0 }
            .joined(separator: "/")
    }

    /// `<repo>/resolve/<revision>/<path>` on Hugging Face.
    func hubPath(_ file: ModelFile) -> String {
        let path = file.path.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
        return "\(repo)/resolve/\(revision)/\(path.joined(separator: "/"))"
    }
}

/// `whisper/Resources/models.json` (Contents/Resources/speech/models.json in the app; sealed by the
/// app's signature): every model Operator downloads, with sizes and hashes. Written by
/// scripts/model-manifest.py; scripts/publish-models.sh uploads exactly these files.
struct ModelManifest: Decodable {
    let models: [ModelRepo]

    static func load(_ url: URL) throws -> ModelManifest {
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw WorkerError("The speech engine cannot find its model list (\(url.lastPathComponent)). Reinstall the app.")
        }
        let manifest: ModelManifest
        do { manifest = try JSONDecoder().decode(ModelManifest.self, from: data) } catch {
            throw WorkerError("The speech engine's model list is damaged (\(error)). Reinstall the app.")
        }
        try manifest.validate()
        return manifest
    }

    /// Hex digests of the right length, sizes above zero, unique keys and paths.
    func validate() throws {
        func hex(_ s: String, _ count: Int) -> Bool { s.count == count && s.allSatisfy { $0.isHexDigit && !$0.isUppercase } }
        guard Set(models.map(\.key)).count == models.count else { throw WorkerError("The model list has duplicate keys.") }
        for model in models {
            // A `url` model's revision is a name: one path component, never "." or "..".
            let named = model.url != nil && !model.revision.isEmpty && !model.revision.contains("/") && model.revision != "." && model.revision != ".."
            guard hex(model.revision, 40) || named, !model.files.isEmpty, Set(model.files.map(\.path)).count == model.files.count,
                  model.repo.split(separator: "/").count == 2 else {
                throw WorkerError("The model list's entry \(model.key) is invalid.")
            }
            for file in model.files where !(file.size > 0 && hex(file.sha256, 64) && (hex(file.blob, 64) || hex(file.blob, 40))
                                             && !file.path.split(separator: "/").contains("..") && !file.path.hasPrefix("/")) {
                throw WorkerError("The model list's file \(model.key)/\(file.path) is invalid.")
            }
        }
    }

    func model(_ key: String) -> ModelRepo? { models.first { $0.key == key } }

    /// The bundled manifest, read once.
    static func standard() throws -> ModelManifest {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        let manifest = try load(speechResourceDirectory().appendingPathComponent("models.json"))
        cached = manifest
        return manifest
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: ModelManifest?
}

/// The word lists, cleanup rules and model list (whisper/Resources in the checkout):
/// OPERATOR_SPEECH_RESOURCES, else `speech` next to the binary (Contents/Resources/speech in the app),
/// else the checkout's whisper/Resources for src-tauri/binaries/operator-stt.
func speechResourceDirectory() throws -> URL {
    var candidates: [URL] = []
    if let dir = ProcessInfo.processInfo.environment["OPERATOR_SPEECH_RESOURCES"], !dir.isEmpty {
        candidates.append(URL(fileURLWithPath: dir))
    }
    let exe = executableDirectory()
    candidates += [exe.appendingPathComponent("speech"), exe.appendingPathComponent("../../whisper/Resources").standardized]
    for dir in candidates where FileManager.default.fileExists(atPath: dir.appendingPathComponent("cleanup_rules.json").path) {
        return dir
    }
    throw WorkerError("The speech engine cannot find its resources (cleanup_rules.json).")
}

/// Where a file comes from: Operator's download server first (`OPERATOR_MODEL_BASE_URL`, set by the app
/// from the build-time MODEL_BASE_URL; empty means none), then Hugging Face (`HF_ENDPOINT`, else
/// huggingface.co). Both serve the same pinned bytes; the manifest's hash decides.
struct DownloadSource {
    enum Kind { case mirror, hub, direct }
    let kind: Kind
    let base: String

    var label: String { kind == .mirror ? "Operator's download server" : kind == .hub ? "Hugging Face" : URL(string: base)?.host ?? base }

    func url(_ repo: ModelRepo, _ file: ModelFile) -> URL? {
        switch kind {
        case .mirror: return URL(string: "\(base)/\(repo.mirrorPath(file))")
        case .hub: return URL(string: "\(base)/\(repo.hubPath(file))")
        case .direct:
            let path = file.path.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            return URL(string: "\(base)/\(path.joined(separator: "/"))")
        }
    }

    static func trimmed(_ s: String) -> String { String(s.trimmingCharacters(in: .whitespaces).reversed().drop { $0 == "/" }.reversed()) }

    /// The servers to try, in order. A base that is not an http(s) address is ignored.
    static func configured(environment: [String: String] = ProcessInfo.processInfo.environment) -> [DownloadSource] {
        var sources: [DownloadSource] = []
        let mirror = trimmed(environment["OPERATOR_MODEL_BASE_URL"] ?? "")
        if let scheme = URL(string: mirror)?.scheme?.lowercased(), ["http", "https"].contains(scheme) {
            sources.append(DownloadSource(kind: .mirror, base: mirror))
        }
        let hub = trimmed(environment["HF_ENDPOINT"] ?? "")
        sources.append(DownloadSource(kind: .hub, base: hub.isEmpty ? "https://huggingface.co" : hub))
        return sources
    }
}

/// Downloads a pinned model revision into the Hugging Face cache layout:
/// `blobs/<blob>` plus `snapshots/<revision>/<file>` symlinks. Each file comes from the first
/// source that delivers it with the manifest's SHA-256 (a wrong file from any source is rejected
/// and the next source tried). Partial files (`blobs/<blob>.incomplete`) resume with a Range
/// request, from whichever source is tried next. A lock file keeps two workers (Operator and Operator
/// Dev share the cache) from writing the same files.
final class ModelDownloader: NSObject, URLSessionDataDelegate {
    enum Failure: Error, CustomStringConvertible {
        case network(String)
        /// The server could not be reached at all (no connection, unknown host, no answer).
        case unreachable(String)
        /// This Mac has no internet connection.
        case offline
        case http(Int, String)
        case checksum(String)
        case disk(needed: Int64, free: Int64)
        case metadata(String)
        case cancelled
        /// Every source failed for one file: (source label, failure) in the order tried.
        case sources(String, [(String, Failure)])

        var description: String { message("speech model") }

        func message(_ noun: String) -> String {
            switch self {
            case .network(let message), .unreachable(let message):
                return "Could not download the \(noun): \(message) Check the internet connection, then try again."
            case .offline:
                return "Could not download the \(noun): this Mac is offline. Connect to the internet, then try again. "
                    + "The download continues where it stopped."
            case .http(let status, let path):
                return "Could not download the \(noun): the server answered \(status) for \(path). Try again later."
            case .checksum(let path):
                return "The downloaded \(noun) file \(path) was damaged. Try again later."
            case .disk(let needed, let free):
                return "Not enough free disk space to download the \(noun): it needs \(ModelDownloader.gigabytes(needed)) "
                    + "and \(ModelDownloader.gigabytes(free)) is free. Free up space, then try again."
            case .metadata(let message):
                return "Could not download the \(noun): \(message)"
            case .cancelled:
                return "The \(noun) download was cancelled."
            case .sources(let path, let tried):
                if tried.count == 1 { return tried[0].1.message(noun) }
                if tried.contains(where: { if case .offline = $0.1 { return true } else { return false } }) {
                    return Failure.offline.message(noun)
                }
                if tried.allSatisfy({ if case .checksum = $0.1 { return true } else { return false } }) {
                    return "The downloaded \(noun) file \(path) was damaged on every download server. Try again later."
                }
                let reasons = tried.map { "\($0.0): \($0.1.reason)" }.joined(separator: "; ")
                return "Could not download the \(noun) from any download server (\(reasons)). "
                    + "Check the internet connection, then try again later."
            }
        }

        /// A few words for a combined message.
        var reason: String {
            switch self {
            case .network(let message), .unreachable(let message): return message.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            case .offline: return "offline"
            case .http(let status, _): return "error \(status)"
            case .checksum: return "damaged file"
            default: return description
            }
        }

        /// Problems of this Mac, not of a server: trying another server does not help.
        var isLocal: Bool {
            switch self {
            case .disk, .metadata, .cancelled, .offline: return true
            default: return false
            }
        }
    }

    static func gigabytes(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1e9) }

    /// Space kept free beyond the download itself.
    static let diskMargin: Int64 = 256 << 20
    /// Pause before network retry n (seconds × n); tests shorten it.
    static let retryDelay = Double(ProcessInfo.processInfo.environment["OPERATOR_TEST_RETRY_DELAY"] ?? "") ?? 1

    let repo: ModelRepo
    let data: URL
    let sources: [DownloadSource]
    /// Bytes present so far and in total, across all files that need downloading.
    let progress: (Int64, Int64) -> Void
    let log: (String) -> Void
    /// Polled while downloading; true stops the download (the partial file stays for a resume).
    var cancelled: () -> Bool = { false }
    /// Sources that could not be reached during this run; later files skip them.
    private var unreachable = Set<String>()

    init(repo: ModelRepo, data: URL, sources: [DownloadSource] = DownloadSource.configured(),
         progress: @escaping (Int64, Int64) -> Void, log: @escaping (String) -> Void = { _ in }) {
        self.repo = repo
        self.data = data
        self.sources = sources
        self.progress = progress
        self.log = log
    }

    private var root: URL { repo.cache(data: data) }
    private var blobs: URL { root.appendingPathComponent("blobs") }
    private var snapshot: URL { root.appendingPathComponent("snapshots").appendingPathComponent(repo.revision) }

    /// Returns the complete snapshot folder, downloading what is missing.
    func run() throws -> URL {
        if let dir = repo.completeSnapshot(data: data) { return dir }
        let fm = FileManager.default
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
        let lock = open(root.appendingPathComponent(".operator-download.lock").path, O_CREAT | O_RDWR, 0o644)
        guard lock >= 0 else { throw Failure.metadata("cannot create the download lock in \(root.path).") }
        defer { close(lock) }
        flock(lock, LOCK_EX)
        // Another worker may have finished while this one waited for the lock.
        if let dir = repo.completeSnapshot(data: data) { return dir }

        var missing: [ModelFile] = []
        for file in repo.files {
            if size(of: blobs.appendingPathComponent(file.blob)) == file.size {
                try link(file)
            } else {
                missing.append(file)
            }
        }
        // Small files first, so an interrupted weights download leaves only one partial file.
        missing.sort { $0.size < $1.size }
        let total = missing.reduce(Int64(0)) { $0 + $1.size }
        var present = missing.reduce(Int64(0)) { $0 + min(size(of: partial($1)) ?? 0, $1.size) }
        try checkDisk(needed: total - present)
        progress(present, total)
        for file in missing {
            if cancelled() { throw Failure.cancelled }
            let before = min(size(of: partial(file)) ?? 0, file.size)
            try fetch(file) { bytes in self.progress(present - before + bytes, total) }
            present += file.size - before
            try link(file)
        }
        progress(total, total)
        guard let dir = repo.completeSnapshot(data: data) else { throw Failure.metadata("the model folder is incomplete after the download.") }
        return dir
    }

    // MARK: Disk

    private func size(of url: URL) -> Int64? {
        // Follows symlinks: blobs that huggingface_hub wrote may link into a shared blob store.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path) else { return nil }
        return (attributes[.size] as? NSNumber)?.int64Value
    }

    private func partial(_ file: ModelFile) -> URL { blobs.appendingPathComponent(file.blob + ".incomplete") }

    private func checkDisk(needed: Int64) throws {
        guard needed > 0 else { return }
        let values = try? blobs.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let free = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
        if let override = ProcessInfo.processInfo.environment["OPERATOR_TEST_FREE_BYTES"].flatMap(Int64.init) {
            if needed + Self.diskMargin > override { throw Failure.disk(needed: needed, free: override) }
            return
        }
        if let free, needed + Self.diskMargin > free { throw Failure.disk(needed: needed, free: free) }
    }

    /// `snapshots/<revision>/<file>` -> `../../blobs/<blob>`, replaced atomically.
    private func link(_ file: ModelFile) throws {
        let destination = snapshot.appendingPathComponent(file.path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let depth = file.path.split(separator: "/").count + 1
        let target = String(repeating: "../", count: depth) + "blobs/" + file.blob
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: destination.path)) == target { return }
        let temporary = destination.path + ".operator-\(getpid())"
        unlink(temporary)
        guard symlink(target, temporary) == 0, rename(temporary, destination.path) == 0 else {
            unlink(temporary)
            throw Failure.metadata("cannot link \(file.path): \(String(cString: strerror(errno))).")
        }
    }

    // MARK: Sources

    /// Tries each source in order until one delivers the file with the pinned hash.
    private func fetch(_ file: ModelFile, progress: @escaping (Int64) -> Void) throws {
        var tried: [(String, Failure)] = []
        let usable = sources.filter { !unreachable.contains($0.base) }
        for (index, source) in usable.enumerated() {
            guard let url = source.url(repo, file) else { continue }
            do {
                try fetch(file, from: url, lastResort: index == usable.count - 1, progress: progress)
                log("\(file.path): from \(source.label)")
                return
            } catch let failure as Failure {
                if failure.isLocal { throw failure }
                switch failure {
                case .network, .unreachable: unreachable.insert(source.base)
                default: break
                }
                log("\(file.path): \(source.label) failed (\(failure.reason))")
                tried.append((source.label, failure))
            }
        }
        throw Failure.sources(file.path, tried)
    }

    /// Downloads one file from one address, resuming a partial file, then verifies it and renames
    /// it into place. Network failures and server errors retry (resuming) up to three times; a
    /// mismatch after a resume starts over once, since the earlier part may be the damaged one.
    /// A server that cannot be reached at all is retried only when no other source is left.
    private func fetch(_ file: ModelFile, from url: URL, lastResort: Bool, progress: @escaping (Int64) -> Void) throws {
        let partial = partial(file)
        var networkRetries = 0, restarted = false
        while true {
            do {
                let (digest, resumed) = try transfer(file, from: url, to: partial, progress: progress)
                if digest == file.sha256 {
                    guard rename(partial.path, blobs.appendingPathComponent(file.blob).path) == 0 else {
                        throw Failure.metadata("cannot move \(file.path) into place: \(String(cString: strerror(errno))).")
                    }
                    return
                }
                try? FileManager.default.removeItem(at: partial)
                log("\(file.path): checksum mismatch (got \(digest))")
                if resumed && !restarted {
                    restarted = true
                    continue
                }
                throw Failure.checksum(file.path)
            } catch let failure as Failure {
                switch failure {
                case .checksum:
                    // A wrong length: the partial file holds the wrong bytes.
                    try? FileManager.default.removeItem(at: partial)
                    throw failure
                case .unreachable where !lastResort:
                    throw failure
                case .network, .unreachable, .http(500...599, _), .http(429, _):
                    networkRetries += 1
                    if networkRetries > 3 { throw failure }
                    log("\(file.path): \(failure.reason); retrying")
                    Thread.sleep(forTimeInterval: Self.retryDelay * Double(networkRetries))
                default:
                    throw failure
                }
            }
        }
    }

    // MARK: Transfer

    // One transfer at a time; the delegate queue is serial.
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var written: Int64 = 0
    private var offset: Int64 = 0
    private var failure: Failure?
    private var current: ModelFile?
    private var report: ((Int64) -> Void)?
    private var reported = Date.distantPast
    private let finished = DispatchSemaphore(value: 0)

    /// Returns the SHA-256 of the complete file and whether it continued an earlier partial file.
    private func transfer(_ file: ModelFile, from url: URL, to partial: URL, progress: @escaping (Int64) -> Void) throws -> (String, Bool) {
        let fm = FileManager.default
        var existing = size(of: partial) ?? 0
        if existing > file.size {
            try? fm.removeItem(at: partial)
            existing = 0
        }
        if existing == 0 { fm.createFile(atPath: partial.path, contents: nil) }
        let handle = try FileHandle(forUpdating: partial)
        defer { try? handle.close() }
        // Hash what an earlier attempt left, then continue after it.
        var hasher = SHA256()
        try handle.seek(toOffset: 0)
        var read: Int64 = 0
        while read < existing {
            guard let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            read += Int64(chunk.count)
        }
        existing = read
        try handle.truncate(atOffset: UInt64(existing))
        if existing == file.size { return (Self.hex(hasher), true) }
        if existing > 0 { log("\(file.path): resuming at \(existing) of \(file.size) bytes") }

        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue("operator-stt", forHTTPHeaderField: "User-Agent")
        if existing > 0 { request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range") }

        self.handle = handle
        self.hasher = hasher
        written = existing
        offset = existing
        failure = nil
        current = file
        report = progress
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: queue)
        session.dataTask(with: request).resume()
        finished.wait()
        session.finishTasksAndInvalidate()
        self.handle = nil
        report = nil
        if let failure { throw failure }
        progress(written)
        guard written == file.size else {
            throw Failure.network("\(file.path) ended after \(written) of \(file.size) bytes.")
        }
        return (Self.hex(self.hasher), offset > 0)
    }

    private static func hex(_ hasher: SHA256) -> String { hasher.finalize().map { String(format: "%02x", $0) }.joined() }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Keep the Range header on the redirect to the CDN.
        var next = request
        if let range = task.originalRequest?.value(forHTTPHeaderField: "Range") { next.setValue(range, forHTTPHeaderField: "Range") }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let file = current!
        let range = http?.value(forHTTPHeaderField: "Content-Range") ?? ""
        // A server that names another length serves another file: reject it before the transfer.
        let announced: Int64? = status == 206 ? range.split(separator: "/").last.flatMap { Int64($0) }
            : status == 200 && response.expectedContentLength >= 0 && http?.value(forHTTPHeaderField: "Content-Encoding") == nil
                ? response.expectedContentLength : nil
        if let announced, announced != file.size {
            failure = .checksum(file.path)
            completionHandler(.cancel)
        } else if status == 206, range.hasPrefix("bytes \(offset)-") {
            completionHandler(.allow)
        } else if status == 200 {
            // The server ignored the range: start over.
            if offset > 0 {
                log("\(file.path): the server does not resume; downloading from the start")
                try? handle?.truncate(atOffset: 0)
                hasher = SHA256()
                written = 0
                offset = 0
            }
            completionHandler(.allow)
        } else {
            if status == 416 { try? handle?.truncate(atOffset: 0) }
            failure = status == 416 ? .network("the partial \(file.path) did not match the server's file.") : .http(status, file.path)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, let handle, let file = current else { return }
        if cancelled() {
            failure = .cancelled
            dataTask.cancel()
            return
        }
        if written + Int64(data.count) > file.size {
            failure = .checksum(file.path)
            dataTask.cancel()
            return
        }
        do {
            try handle.write(contentsOf: data)
        } catch {
            failure = .metadata("cannot write \(file.path): \(error.localizedDescription)")
            dataTask.cancel()
            return
        }
        hasher.update(data: data)
        written += Int64(data.count)
        if Date().timeIntervalSince(reported) >= 0.25 {
            reported = Date()
            report?(written)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, failure == nil {
            let offline: Set<URLError.Code> = [.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff]
            let unreached: Set<URLError.Code> = [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed,
                                                 .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                                                 .serverCertificateHasUnknownRoot, .appTransportSecurityRequiresSecureConnection]
            if let code = (error as? URLError)?.code, offline.contains(code) {
                failure = .offline
            } else if let code = (error as? URLError)?.code, unreached.contains(code) || (code == .timedOut && written == offset) {
                failure = .unreachable(error.localizedDescription)
            } else {
                failure = .network(error.localizedDescription)
            }
        }
        finished.signal()
    }
}
