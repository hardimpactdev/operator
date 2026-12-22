#!/usr/bin/env python3
"""Real-model exactness checks for two speed changes that must not change any output bit.

  python3 whisper/scripts/model_exactness_check.py <models dir> [--work DIR]

1. Cohere's per-token cross-attention query from the split query rows (Model/Cohere.swift,
   `splitQuery`) against the full Q/K/V projection: every decode step's logits, all tokens.
2. Whisper in detect mode reusing language detection's cross-attention keys and values for the
   window's decode (Model/Transcriber.swift) against projecting them again: tokens, average
   log probability, no-speech probability and language, bit for bit.

Instruments only a DISPOSABLE copy of the worker source (a switch for each old path and a
comparison main), builds it under mac/build, and runs it on synthetic `say` clips (English,
Dutch, German; short to over 35 s). The shipping worker has no test flag. <models dir> is a
Hugging Face hub folder's parent (`<data>/models`) holding Cohere Transcribe and Whisper Turbo.
Needs whisper/.deps (scripts/build-whisper.sh --deps) and Xcode's Swift.
"""
import argparse, os, shutil, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CLIPS = [
    ("en-tiny", "Daniel", "en", "Undo."),
    ("en-short", "Fred", "en", "Check if the build passed on gpuhost."),
    ("en-names", "Daniel", "en", "Ask Dekkerse whether Forksmith synced the Laya branch in Ghostty."),
    ("en-medium", "Flo (English (UK))", "en", "So the plan for tomorrow is to finish the recording overlay first, then the "
     "menu bar panel, and to check both on a full screen space before lunch. After that we can look at the paste check again."),
    ("nl-short", "Ellen", "nl", "Kun je de build van vanochtend nog even controleren?"),
    ("de-short", "Anna", "de", "Bitte schick mir die Datei bis heute Abend."),
    ("en-long", "Daniel", "en", " ".join([
        "This is a longer dictation to test how the speech model handles audio that runs past the thirty five second boundary.",
        "The recording should be split at the quietest moment in the last five seconds before that boundary.",
        "After the split, the second part is transcribed on its own, and the two texts are joined with a space.",
        "We want the result to stay exactly the same between the two builds, word for word and comma for comma.",
        "If anything changes, the change in the encoder or the decoder was not exact.",
        "Finally, the last sentence ends here, after more than forty seconds of speech."])),
]

MAIN = r'''import Foundation
import MLX
func bits(_ a: MLXArray) -> [UInt16] { a.asType(.float16).asArray(UInt16.self) }
let args = CommandLine.arguments
let cohereDir = URL(fileURLWithPath: args[1]), whisperDir = URL(fileURLWithPath: args[2])
var failures = 0, checks = 0
func check(_ ok: Bool, _ what: String) { checks += 1; if !ok { failures += 1; print("FAIL: \(what)") } }
let clips: [(path: String, language: String)] = args.dropFirst(3).map { let p = $0.split(separator: "=", maxSplits: 1); return (String(p[1]), String(p[0])) }

// 1. Cohere: split query rows against the full projection.
do {
    let t = try! CohereTranscriber(directory: cohereDir)
    let layers = t.model.decoder.core.layers
    let rows = layers.map { $0.crossAttention.queryRows }
    func run(_ audio: [Float], language: String) -> (steps: [[UInt16]], tokens: [Int]) {
        let cache = t.model.encode(CohereFeatures.compute(audio)!)
        eval(cache.flatMap { [$0.crossKeys, $0.crossValues] })
        let prompt = try! t.tokenizer.prompt(language: language)
        var steps: [[UInt16]] = [], out: [Int] = []
        var logits = t.model.step(MLXArray(prompt.map(Int32.init)).reshaped(1, -1), start: 0, cache: cache)
        var position = prompt.count
        while true {
            eval(logits); steps.append(bits(logits))
            let token = argMax(logits, axis: -1).item(Int.self)
            if token == t.endOfText || out.count >= 24 + audio.count * 12 / 16000 { break }
            out.append(token)
            logits = t.model.step(MLXArray([Int32(token)]).reshaped(1, 1), start: position, cache: cache)
            position += 1
        }
        return (steps, out)
    }
    for clip in clips {
        let audio = try! WAV.read(URL(fileURLWithPath: clip.path))
        let ranges = CohereTranscriber.chunks(audio.count) { a, b in var s: Float = 0; for i in a..<b { s += audio[i] * audio[i] }; return (s / Float(b - a)).squareRoot() }
        for r in ranges {
            let chunk = Array(audio[r])
            for l in layers { l.crossAttention.queryRows = nil }
            let full = run(chunk, language: clip.language)
            for (l, q) in zip(layers, rows) { l.crossAttention.queryRows = q }
            let split = run(chunk, language: clip.language)
            check(split.tokens == full.tokens && split.steps == full.steps,
                  "Cohere \((clip.path as NSString).lastPathComponent) \(r): split query logits differ")
            Memory.clearCache()
        }
    }
    print("Cohere split query: \(clips.count) clips, every step's logits compared")
}

// 2. Whisper detect mode: detection's cross keys/values reused for the decode.
do {
    let t = Transcriber(model: try! Whisper.load(directory: whisperDir), tokenizer: try! WhisperTokenizer(directory: whisperDir))
    for clip in clips {
        let audio = try! WAV.read(URL(fileURLWithPath: clip.path))
        let mel = Mel.logMel(audio, nMels: t.model.dims.nMels)
        let size = min(Mel.nFrames, mel.dim(0) - Mel.nFrames)
        var window = mel[0..<size]
        if size < Mel.nFrames { window = MLX.padded(window, widths: [.init((0, Mel.nFrames - size)), .init((0, 0))]) }
        window = window.asType(.float16).expandedDimensions(axis: 0)
        let encoded = t.model.encoder(window)
        eval(encoded)
        for prompt in [[Int](), t.tok.encode(" Dekkerse, Forksmith, Laya, Ghostty")] {
            Transcriber.reuseDetection = false
            let again = t.decodeWindow(mel: window, language: nil, prompt: prompt, encoded: encoded)
            Transcriber.reuseDetection = true
            let reused = t.decodeWindow(mel: window, language: nil, prompt: prompt, encoded: encoded)
            check(reused.tokens == again.tokens && reused.language == again.language
                  && reused.avgLogprob.bitPattern == again.avgLogprob.bitPattern
                  && reused.noSpeechProb.bitPattern == again.noSpeechProb.bitPattern,
                  "Whisper \((clip.path as NSString).lastPathComponent) prompt \(prompt.count): reused detection keys differ")
            Memory.clearCache()
        }
    }
    print("Whisper detection reuse: \(clips.count) clips, with and without a prompt")
}
print(failures == 0 ? "Model exactness: \(checks) checks bit-identical." : "Model exactness: \(failures) of \(checks) checks failed.")
exit(failures == 0 ? 0 : 1)
'''


def instrument(package):
    cohere = package / "Sources/OperatorWhisper/Model/Cohere.swift"
    s = cohere.read_text()
    old = "    private(set) var queryRows: Linear?"
    assert s.count(old) == 1, "Cohere queryRows not found"
    cohere.write_text(s.replace(old, "    var queryRows: Linear?"))
    transcriber = package / "Sources/OperatorWhisper/Model/Transcriber.swift"
    s = transcriber.read_text()
    old, new = "            cross = detected.map(\\.1)", "            if Transcriber.reuseDetection { cross = detected.map(\\.1) }"
    assert s.count(old) == 1, "Whisper detection reuse not found"
    s = s.replace(old, new)
    old = "final class Transcriber {\n"
    assert s.count(old) == 1
    s = s.replace(old, old + "    nonisolated(unsafe) static var reuseDetection = true\n")
    transcriber.write_text(s)
    (package / "Sources/OperatorWhisper/main.swift").write_text(MAIN)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("models", type=Path)
    p.add_argument("--work", type=Path, default=ROOT / "build/model-exactness")
    a = p.parse_args()
    hub = a.models.resolve() / "huggingface/hub"
    def snapshot(name):
        found = sorted((hub / name / "snapshots").glob("*/config.json"))
        if not found:
            sys.exit(f"no {name} in {hub}")
        return found[0].parent
    cohere = snapshot("models--mlx-community--cohere-transcribe-2.0-8bit")
    whisper = snapshot("models--mlx-community--whisper-large-v3-turbo-asr-fp16")
    deps = ROOT / "whisper/.deps/mlx-swift"
    metallib = ROOT / "whisper/.deps/mlx-metal/mlx.metallib"
    if not deps.is_dir() or not metallib.is_file():
        sys.exit("run scripts/build-whisper.sh --deps first")
    work = a.work.resolve()
    package = work / "package"
    if package.exists():
        shutil.rmtree(package)
    package.mkdir(parents=True)
    shutil.copytree(ROOT / "whisper/Sources", package / "Sources")
    manifest = (ROOT / "whisper/Package.swift").read_text().replace('.package(path: ".deps/mlx-swift")', f'.package(path: "{deps}")')
    (package / "Package.swift").write_text(manifest)
    instrument(package)
    scratch = work / "scratch"
    subprocess.run(["swift", "build", "-c", "release", "--build-system", "native", "--package-path", str(package),
                    "--scratch-path", str(scratch), "--product", "operator-stt", "-q"], check=True)
    binary = scratch / "release/operator-stt"
    shutil.copy(metallib, binary.parent / "mlx.metallib")
    clips = work / "clips"
    clips.mkdir(exist_ok=True)
    arguments = []
    for name, voice, language, text in CLIPS:
        wav = clips / f"{name}.wav"
        if not wav.exists():
            subprocess.run(["say", "-v", voice, "-o", str(wav), "--data-format=LEI16@16000", text], check=True)
        arguments.append(f"{language}={wav}")
    sys.exit(subprocess.run([str(binary), str(cohere), str(whisper), *arguments], stderr=subprocess.DEVNULL).returncode)


if __name__ == "__main__":
    main()
