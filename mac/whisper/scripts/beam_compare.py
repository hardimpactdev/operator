"""Greedy vs beam search in operator-stt: latency and every text difference.

Usage: python3 beam_compare.py <clips dir> <out dir> [--runs N] [--beam 5] [--swift BIN]

One operator-stt process (models/ linked from the installed app's cache). For every clip,
detect mode and the fixed language, with the dictionary on *-names clips: one warm-up and N
timed runs per decoder, alternating greedy and beam per clip. Median of the worker's own
`seconds`. Writes beam.json and prints a table plus the differences.
"""
import argparse, json, os, statistics, subprocess, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MODELS = Path.home() / "Library/Application Support/com.nckrtl.operator/models"
p = argparse.ArgumentParser()
p.add_argument("clips"); p.add_argument("out")
p.add_argument("--runs", type=int, default=5)
p.add_argument("--beam", type=int, default=5)
p.add_argument("--swift", default=str(ROOT / "src-tauri/binaries/operator-stt"))
args = p.parse_args()
out = Path(args.out); out.mkdir(parents=True, exist_ok=True)

with tempfile.TemporaryDirectory() as data:
    os.symlink(MODELS, Path(data) / "models")
    proc = subprocess.Popen([args.swift, data], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            text=True, env={"OPERATOR_SPEECH_RESOURCES": str(ROOT / "whisper/Resources"), **os.environ})

    def send(request, until=("result", "error", "loaded")):
        proc.stdin.write(json.dumps(request) + "\n"); proc.stdin.flush()
        while True:
            event = json.loads(proc.stdout.readline())
            if event["type"] in until:
                return event

    send({"action": "load", "model": "whisper-turbo"})
    rows = []
    for clip in sorted(Path(args.clips).glob("*.wav")):
        language = clip.stem.split("-")[0]
        for mode in ("auto", language):
            if mode != "auto" and language not in ("en", "nl", "de", "es", "fr"):
                continue
            base = {"action": "transcribe", "model": "whisper-turbo", "path": str(clip), "language": mode,
                    "dictionary": ["Dekkerse", "Forksmith", "Laya", "Ghostty"] if clip.stem.endswith("-names") else []}
            row = {"clip": clip.stem, "mode": mode}
            for name, beam in (("greedy", 1), ("beam", args.beam)):
                results = [send({**base, "beamSize": beam, "requestId": f"{clip.stem}-{name}-{i}"}) for i in range(1 + args.runs)]
                row[name] = {"text": results[-1].get("text"), "seconds": statistics.median(r.get("seconds", 0) for r in results[1:]),
                             "stable": len({r.get("text") for r in results}) == 1, "duration": results[-1].get("duration")}
            rows.append(row)
    proc.stdin.close(); proc.wait()

json.dump(rows, open(out / "beam.json", "w"), ensure_ascii=False, indent=1)
print(f"| Clip | Mode | Length | Greedy s | Beam {args.beam} s | Extra | Same text |\n|---|---|---:|---:|---:|---:|---|")
for r in rows:
    g, b = r["greedy"], r["beam"]
    print(f"| {r['clip']} | {r['mode']} | {g['duration'] or 0:.1f} s | {g['seconds']:.3f} | {b['seconds']:.3f} | "
          f"{(b['seconds'] - g['seconds']) * 1000:+.0f} ms | {'yes' if g['text'] == b['text'] else 'NO'} |")
print("\nDifferences:")
for r in rows:
    if r["greedy"]["text"] != r["beam"]["text"]:
        print(f"- {r['clip']} ({r['mode']})\n  greedy: {r['greedy']['text']}\n  beam:   {r['beam']['text']}")
print(f"\nStable across runs: {all(r[k]['stable'] for r in rows for k in ('greedy', 'beam'))}")
