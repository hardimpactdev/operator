"""Silero pause detection with the bundled model, through the built operator-native (`--pause-check`).

  python3 scripts/test-pause-vad.py [operator-native]

Builds recordings from macOS `say` phrases (16 kHz) with pauses of known length and checks that
operator-native, reading them in uneven capture-sized blocks: loads the bundled model; gives one
probability per whole 4096-sample chunk; cuts only inside pauses of at least 1.024 s, 350 ms before
the detecting chunk's end, and never inside a 0.4 s hesitation; finds the same pauses at -30 dB
(running gain) and with a faint noise floor instead of digital silence. Part of `bun run test`
when operator-native is built.
"""
import json, os, random, struct, subprocess, sys, tempfile, wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
binary = sys.argv[1] if len(sys.argv) > 1 else str(ROOT / "src-tauri/binaries/operator-native")
RATE, CHUNK = 16000, 4096
PHRASES = ["Please send the report to the team before Friday.",
           "Then we check the build on the staging server.",
           "And after that we plan the release."]


def say(text, path):
    subprocess.run(["say", "-v", "Samantha", "-o", str(path), "--data-format=LEI16@16000", text], check=True)
    with wave.open(str(path)) as w:
        assert (w.getframerate(), w.getnchannels(), w.getsampwidth()) == (RATE, 1, 2)
        return list(struct.unpack(f"<{w.getnframes()}h", w.readframes(w.getnframes())))


def trim(x):
    """The phrase without the voice's own leading/trailing silence."""
    loud = [i for i, v in enumerate(x) if abs(v) > 300]
    return x[loud[0]:loud[-1] + 1]


def write(path, x):
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(RATE)
        w.writeframes(struct.pack(f"<{len(x)}h", *x))


problems = []
with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    a, b, c = (trim(say(t, tmp / f"p{i}.wav")) for i, t in enumerate(PHRASES))
    rng = random.Random(7)

    def gap(seconds, noise):
        return [int(rng.gauss(0, noise)) if noise else 0 for _ in range(int(seconds * RATE))]

    def build(noise, scale):
        # 0.3 s lead, A, 1.5 s pause, B, 0.4 s hesitation, C, 1.5 s silence.
        parts = [gap(0.3, noise), a, gap(1.5, noise), b, gap(0.4, noise), c, gap(1.5, noise)]
        x, spans, at = [], [], 0
        for k, p in enumerate(parts):
            if k in (2, 4, 6):
                spans.append((at, at + len(p)))
            x += p; at += len(p)
        return [max(-32768, min(32767, round(v * scale))) for v in x], spans

    cases = {"clean": build(0, 1.0), "quiet -30 dB": build(0, 10 ** (-30 / 20)), "noise floor": build(30, 1.0)}
    files = []
    for name, (x, spans) in cases.items():
        path = tmp / f"{name.replace(' ', '_')}.wav"
        write(path, x)
        files.append((name, path, len(x), spans))
    proc = subprocess.run([binary, "--pause-check", *[str(p) for _, p, _, _ in files]], capture_output=True, text=True, timeout=60)
    if proc.returncode != 0:
        sys.exit(f"operator-native --pause-check failed: {proc.stderr.strip()}")
    lines = [json.loads(l) for l in proc.stdout.splitlines()]
    if "silero-vad" not in lines[0].get("model", ""):
        problems.append(f"model not loaded from the bundle: {lines[0]}")
    results, sentences = {}, {}
    for (name, _, n, spans), r in zip(files, lines[1:]):
        if len(r["probabilities"]) != n // CHUNK or r["chunks"] != n // CHUNK:
            problems.append(f"{name}: {len(r['probabilities'])} probabilities for {n // CHUNK} whole chunks")
        long_pause, hesitation, tail = spans
        # Sentence cuts ([end, cut, 1], SentenceRule) are checked apart: only inside a gap.
        pauses = [p for p in r["pauses"] if len(p) == 2]
        sentence = [p[:2] for p in r["pauses"] if len(p) == 3]
        sentences[name] = sentence
        if any(not any(s[0] < p[1] < s[1] for s in spans) for p in sentence):
            problems.append(f"{name}: sentence cut outside a gap: {sentence}")
        results[name] = pauses
        if any(end - cut != 5600 or end % CHUNK for end, cut in pauses):
            problems.append(f"{name}: cut not 350 ms before a chunk end: {pauses}")
        inside = [p for p in pauses if long_pause[0] < p[1] < long_pause[1]]
        if len(inside) != 1:
            problems.append(f"{name}: want one cut inside the 1.5 s pause {long_pause}, got {pauses}")
        if any(hesitation[0] - CHUNK <= p[1] <= hesitation[1] + CHUNK for p in pauses):
            problems.append(f"{name}: cut at the 0.4 s hesitation {hesitation}: {pauses}")
        if any(not (long_pause[0] < p[1] < long_pause[1] or tail[0] < p[1] < tail[1]) for p in pauses):
            problems.append(f"{name}: cut outside a pause: {pauses}")
    if results["quiet -30 dB"] != results["clean"]:
        problems.append(f"running gain: quiet recording cut at {results['quiet -30 dB']}, clean at {results['clean']}")

if problems:
    print("\n".join(f"FAIL: {p}" for p in problems)); sys.exit(1)
print(f"Silero pause checks passed: bundled model, whole chunks, cuts inside pauses only, gain, noise floor ({results['clean']}; "
      f"sentence cuts {sentences['clean']})")
