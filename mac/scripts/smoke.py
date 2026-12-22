"""Exercise real model downloads, loading and inference over operator-stt's JSON protocol
(src-tauri/binaries/operator-stt).

Defaults to a public JFK sample in English. --audio adds your own clips; --language takes
several values (auto = detection), and every clip is transcribed in every language."""

import argparse, json, os, queue, subprocess, sys, threading, time, urllib.request
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("--models", nargs="+")
parser.add_argument("--dictionary", nargs="+", default=[])
parser.add_argument("--context", default="")
parser.add_argument("--audio", nargs="+", default=[])
parser.add_argument("--language", nargs="+", default=["en"])
args = parser.parse_args()
root = Path(__file__).resolve().parent.parent
data = Path.home() / "Library/Application Support/com.nckrtl.operator"
work = Path("/tmp/operator-smoke")
work.mkdir(exist_ok=True)
audio = work / "jfk.wav"
if not audio.exists():
    urllib.request.urlretrieve(
        "https://raw.githubusercontent.com/ggml-org/whisper.cpp/master/samples/jfk.wav",
        audio,
    )
clips = [Path(a) for a in args.audio] or [audio]
models = args.models or ["whisper-turbo"]
command = [
    str(root / "src-tauri/binaries/operator-stt"),
    str(data),
]
log = open(work / "speech.log", "w")
p = subprocess.Popen(
    command,
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=log,
    text=True,
    bufsize=1,
)
events = queue.Queue()


def read():
    for line in p.stdout:
        try:
            events.put(json.loads(line))
        except:
            log.write(line)
            log.flush()
    events.put({"type": "error", "message": "Worker exited: " + str(p.poll())})


threading.Thread(target=read, daemon=True).start()


def request(command, wanted, timeout=1200):
    p.stdin.write(json.dumps(command) + "\n")
    p.stdin.flush()
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        item = events.get(timeout=max(0.1, deadline - time.monotonic()))
        if item["type"] in wanted:
            return item
        if item["type"] == "error":
            raise RuntimeError(item.get("message"))
    raise TimeoutError(command)


results = []
try:
    for model in models:
        print("LOADING", model, flush=True)
        try:
            loaded = request({"action": "load", "model": model}, ["loaded"])
            print("LOADED", json.dumps(loaded), flush=True)
            for clip in clips:
                for language in args.language:
                    result = request(
                        {
                            "action": "transcribe",
                            "model": model,
                            "path": str(clip),
                            "language": language,
                            "requestId": f"{model}:{clip.name}:{language}",
                            "dictionary": args.dictionary,
                            "context": args.context,
                        },
                        ["result"],
                    )
                    if not result.get("text"):
                        raise RuntimeError(f"Empty transcription for known speech in {clip.name}")
                    result["loadSeconds"] = loaded["seconds"]
                    result["requestedLanguage"] = language
                    results.append(result)
                    print("RESULT", json.dumps(result, ensure_ascii=False), flush=True)
        except Exception as exc:
            results.append({"model": model, "error": str(exc)})
            print("FAILED", model, str(exc), flush=True)
        (work / "speech-results.json").write_text(json.dumps(results, indent=2))
finally:
    p.terminate()
    p.wait(timeout=10)
    log.close()
if any("error" in row for row in results):
    sys.exit(1)
