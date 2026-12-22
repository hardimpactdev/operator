import Foundation

// operator-stt: Operator's speech worker.
//
//   operator-stt <app data folder>
//
// Newline-delimited JSON requests on stdin, events on stdout, diagnostics on stderr, and
// recordings streamed from operator-native on fd 3 (SessionAudio.swift).
// Whisper large-v3 Turbo on MLX Swift, from the Hugging Face cache in
// <data>/models/huggingface (downloaded on first load). Needs mlx.metallib next to the binary.
//
//   operator-stt download <data folder> [<model key>] [--manifest <models.json>]
//
// Downloads a pinned model (default: whisper-turbo) of the bundled model list (or the given one)
// into that folder's cache, from OPERATOR_MODEL_BASE_URL then HF_ENDPOINT/Hugging Face, and prints
// the same progress events, then {"type":"downloaded","path":...}. Which server sent each file is
// logged on stderr. For tests and scripts.
//
//   operator-stt clean <data folder> qwen35-4b
//
// Post-processing without audio, for evaluation: one JSON object per stdin line
// ({"text", "language", "terms", "before"}; "speculative": false for one-token steps,
// "lengths" for other draft lengths), one result per stdout line (the model's reply, the guard's
// verdict, timings, forward passes and drafted/accepted tokens). The model must be cached.
// OPERATOR_CLEANUP_BACKEND=metal runs Gemma 4 E4B on the Metal engine (no fallback here). Checks:
// {"raw"} gives the model's reply to one rewrite prompt as a digest ("echo": true for the text;
// "reference"; "interruptAfter": n ends the call at the n-th time it asks), {"prepare"} prefills a
// reference line, {"endDictation": true} forgets it, {"warm": true} is the worker's warm-up pass.

WiredMemoryPolicy.configureRefresh()
setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
if arguments.count >= 3, arguments[1] == "download" {
    var rest = Array(arguments.dropFirst(3))
    var manifestPath: String?
    if let at = rest.firstIndex(of: "--manifest"), at + 1 < rest.count {
        manifestPath = rest[at + 1]
        rest.removeSubrange(at...(at + 1))
    }
    let out = ProtocolOutput()
    var noun = "model"
    do {
        let manifest = try manifestPath.map { try ModelManifest.load(URL(fileURLWithPath: $0)) } ?? ModelManifest.standard()
        let key = rest.first ?? Worker.modelKey
        guard let repo = manifest.model(key) else { throw WorkerError("Unknown model: \(key)") }
        noun = repo.noun
        let downloader = ModelDownloader(repo: repo, data: URL(fileURLWithPath: arguments[2]), sources: repo.sources, progress: { bytes, total in
            out.emit("progress", ["bytes": bytes, "totalBytes": total])
        }, log: { try? FileHandle.standardError.write(contentsOf: Data("operator-stt: download: \($0)\n".utf8)) })
        out.emit("downloaded", ["path": try downloader.run().path])
        exit(0)
    } catch {
        out.emit("error", ["message": (error as? ModelDownloader.Failure)?.message(noun) ?? "\(error)"])
        exit(1)
    }
}
//   operator-stt cohere <model folder> <language> <wav>...
//
// Cohere Transcribe on WAV files without the protocol, for measurements: the load, then per file
// its text and timings, one JSON object per line.
// OPERATOR_COHERE_BACKEND=metal runs the Metal engine. OPERATOR_COHERE_TOKEN_IDS=1 prints token ids
// in place of text.
//
//   operator-stt cohere-check <model folder> <language> <wav>...
//
// The Metal engine against MLX on each file, one after the other (never both loaded): tokens,
// a pass with a draft, an interrupted pass, encoder frames and candidate scores. Counts only, no text.
if arguments.count >= 5, arguments[1] == "cohere-check" {
    exit(CohereTool.check(directory: URL(fileURLWithPath: arguments[2]), language: arguments[3], files: Array(arguments.dropFirst(4))))
}
if arguments.count >= 5, arguments[1] == "cohere" {
    exit(CohereTool.run(directory: URL(fileURLWithPath: arguments[2]), language: arguments[3], files: Array(arguments.dropFirst(4))))
}
//   operator-stt detect <Whisper model folder> <speech seconds,...> <wav>...
//
// Whisper's language detection alone on each file's first seconds of speech and on the whole
// file (measurements; Text/SpeechRoute.swift).
if arguments.count >= 5, arguments[1] == "detect" {
    exit(DetectTool.run(directory: URL(fileURLWithPath: arguments[2]),
                        lengths: arguments[3].split(separator: ",").compactMap { Double($0) }, files: Array(arguments.dropFirst(4))))
}
if arguments.count >= 4, arguments[1] == "clean" {
    exit(CleanTool.run(data: URL(fileURLWithPath: arguments[2]), key: arguments[3]))
}
guard arguments.count >= 2 else {
    try? FileHandle.standardError.write(contentsOf: Data("usage: operator-stt <app data folder>\n".utf8))
    exit(2)
}
// A closed pipe must fail a write, not end the worker; once Operator (the parent) is gone, stop at
// once instead of finishing work nobody reads.
signal(SIGPIPE, SIG_IGN)
let appPID = getppid()
let appExit = DispatchSource.makeProcessSource(identifier: appPID, eventMask: .exit, queue: .global())
appExit.setEventHandler { exit(0) }
appExit.resume()
if getppid() != appPID || appPID == 1 { exit(0) }
Worker(data: URL(fileURLWithPath: arguments[1])).run()
