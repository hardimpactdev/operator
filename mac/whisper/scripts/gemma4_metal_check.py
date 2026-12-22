#!/usr/bin/env python3
"""The opt-in Metal engine for Gemma 4 E4B cleanup, through operator-stt's protocol.

    python3 gemma4_metal_check.py <operator-stt> <models dir>

Needs the cached Cohere Transcribe 2 and Gemma 4 E4B models (and E2B and Qwen for their fallback
checks, skipped when absent). Speech comes from `say`; the data folder is made here. It never
downloads. It prints checks and numbers only, never text. It holds /tmp/nick-gpu-bench.lock.

  1. Default: `loadCleanup` without `cleanupBackend` runs MLX and does not load the Metal engine.
  2. `cleanupBackend: "metal"`: the same worker changes engine (one set of weights) and gives the
     same rewrite, Dictionary decisions and layout as MLX; prefills a reference line
     (`prepareCleanup`); prepares the stop in the tail silence (`prepareTail`); survives a stop that
     ends a running tail pass; runs beside the Metal engine for Cohere Transcribe; and returns to MLX.
  3. Fallback to MLX: Gemma 4 E2B, Qwen, and a worker without gemma-kernels.metallib.
     OPERATOR_CLEANUP_BACKEND.
"""
import fcntl, json, os, queue, random, shutil, struct, subprocess, sys, tempfile, threading, time, uuid, wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
binary, models = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
SPEECH, CLEANUP = "cohere-transcribe", "gemma4-e4b"
WORDS = ["Qwen", "Tauri", "Friday"]
checks = []


def check(ok, what):
    checks.append(bool(ok))
    print(("ok   " if ok else "FAIL ") + what, flush=True)


def cached(repo):
    return any((models / "huggingface/hub" / repo / "snapshots").glob("*/config.json"))


def say(text, folder):
    """Speech as 16 kHz mono 16-bit samples, trimmed to the voice."""
    path = Path(folder) / "say.wav"
    subprocess.run(["say", "-o", str(path), "--file-format=WAVE", "--data-format=LEI16@16000", text], check=True)
    with wave.open(str(path)) as w:
        data = w.readframes(w.getnframes())
    values = list(struct.unpack("<%dh" % (len(data) // 2), data))
    loud = [i for i, v in enumerate(values) if abs(v) > 300]
    return values[max(0, loud[0] - 320):loud[-1] + 320]


def recording(parts, rng):
    """Speech and silences (seconds) in order, over a noise floor; 16-bit PCM bytes."""
    samples = []
    for part in parts:
        samples += [0] * int(part * 16000) if isinstance(part, float) else part
    noisy = [max(-32768, min(32767, int(v + rng.gauss(0, 0.0015 * 32768)))) for v in samples]
    return struct.pack("<%dh" % len(noisy), *noisy)


class Worker:
    def __init__(self, binary, **environment):
        self.data = Path(tempfile.mkdtemp(prefix="gemma4-metal-check."))
        (self.data / "models").symlink_to(models)
        env = {k: v for k, v in os.environ.items() if not k.startswith("OPERATOR_")}
        env.update(OPERATOR_SPEECH_RESOURCES=str(ROOT / "whisper/Resources"), OPERATOR_MODEL_BASE_URL="http://127.0.0.1:9",
                   HF_ENDPOINT="http://127.0.0.1:9", **environment)
        read, self.audio = os.pipe()
        # The worker reads audio on fd 3 (the shell makes it from the pipe).
        self.p = subprocess.Popen(["/bin/sh", "-c", f'exec "$0" "$1" 3<&{read}', str(binary), str(self.data)], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1, env=env, pass_fds=(read,))
        os.close(read)
        self.events, self.stderr = queue.Queue(), []
        threading.Thread(target=self._out, daemon=True).start()
        threading.Thread(target=lambda: self.stderr.extend(self.p.stderr), daemon=True).start()
        self.until("online")

    def _out(self):
        for line in self.p.stdout:
            try:
                self.events.put(json.loads(line))
            except ValueError:
                pass
        self.events.put({"type": "EOF"})

    def send(self, **request):
        self.p.stdin.write(json.dumps(request) + "\n")
        self.p.stdin.flush()

    def until(self, kind, request=None, collect=None):
        while True:
            event = self.events.get(timeout=180)
            if event["type"] == "reviewStage" and collect is not None:
                collect.append(event["evidence"])
            if event["type"] == kind and (request is None or event.get("requestId") == request):
                return event
            if event["type"] in ("error", "cleanupError", "EOF"):
                raise AssertionError(f"{event['type']}: {event.get('message')}")

    def load(self, **fields):
        self.send(action="load", model=SPEECH, detector="none", voiceCommands=False, **fields)
        return self.until("loaded")

    def cleanup(self, model=CLEANUP, **fields):
        self.send(action="loadCleanup", model=model, decisionContext=True, rewrite=True, requestId=uuid.uuid4().hex, **fields)
        return self.until("cleanupLoaded")

    def request(self, rid, model=CLEANUP, words=WORDS, **fields):
        return dict(model=SPEECH, language="en", requestId=rid, context="", dictionary=words, postProcessing=model, cleanupEnabled=True,
                    termFix=True, pauseTranscription=True, **fields)

    def dictate(self, pcm, model=CLEANUP, prepare=False, tail=False, stop_after=None, words=WORDS, **fields):
        """One dictation as the app runs it: its requests, its audio in real time, then the stop."""
        rid = uuid.uuid4().hex[:16]
        base = self.request(rid, model, words, **fields)
        self.send(action="prepareSpeech", requestId=rid, language="en")
        prepared = None
        if prepare:
            self.send(action="prepareCleanup", requestId=rid, postProcessing=model, language="en", dictionary=words, context="")
            prepared = self.until("cleanupPrepared", rid)
        if tail:
            self.send(action="prepareTail", samples=0, **base)
        count = len(pcm) // 2 if stop_after is None else min(len(pcm) // 2, int(stop_after * 16000))
        name, start, position = rid.encode(), time.perf_counter() + 0.05, 0
        while position < count:
            size = min(640, count - position)
            delay = start + (position + size) / 16000 - time.perf_counter()
            if delay > 0:
                time.sleep(delay)
            packet = memoryview(bytes([1, len(name)]) + name + struct.pack("<II", position, size) + pcm[position * 2:(position + size) * 2])
            while packet:
                packet = packet[os.write(self.audio, packet):]
            position += size
        trace = []
        self.send(action="transcribe", samples=position, speechEnd=position, **base)
        result = self.until("result", rid, trace)
        stages = {}
        for evidence in trace:
            stages.setdefault(evidence.get("stage"), []).append(evidence)
        return dict(text=result.get("text", ""), stages=stages, prepared=prepared,
                    tail=(result.get("pauseTranscription") or {}).get("tail") or {})

    def footprint(self):
        out = subprocess.run(["footprint", str(self.p.pid)], capture_output=True, text=True).stdout
        line = next(l for l in out.splitlines() if "phys_footprint:" in l)
        value, unit = line.split(":")[1].split()[:2]
        return float(value) * {"KB": 1e-6, "MB": 1e-3, "GB": 1.0}[unit]

    def close(self):
        self.p.stdin.close()
        self.p.wait(timeout=30)
        os.close(self.audio)
        shutil.rmtree(self.data, ignore_errors=True)
        return self.p.returncode


def engines(run):
    return {e.get("engine") for stage in ("qwenRewrite", "qwenDecisions") for e in run["stages"].get(stage, [])}


def choices(run):
    return [e.get("selectedChoices") for e in run["stages"].get("qwenDecisions", [])]


def layout(run):
    return [(e.get("status"), e.get("location"), e.get("output")) for e in run["stages"].get("qwenLayout", [])]


scratch = tempfile.mkdtemp(prefix="gemma4-metal-speech.")
rng = random.Random(5)
first = say("We use Quen for the cleanup and the Towery app for the build.", scratch)
second = say("Then update the ticket and close it before Friday.", scratch)
short = recording([0.3, first, 0.06], rng)
long = recording([0.3, first, 0.5, second, 0.06], rng)
paused = recording([0.3, first, 1.1], rng)
lock = open("/tmp/nick-gpu-bench.lock", "a")
fcntl.flock(lock, fcntl.LOCK_EX)

# 1 and 2: one worker, MLX by default, then Metal, then MLX again.
worker = Worker(binary)
worker.load()
loaded = worker.cleanup()
check(loaded.get("cleanupBackend") == "mlx" and loaded.get("cleanupFallback") is None, "default loadCleanup runs MLX")
worker.dictate(short)  # warm
mlx = worker.dictate(short)
mlx_long = worker.dictate(long, layout=True)
check(bool(mlx["text"]) and bool(mlx_long["text"]), "MLX cleans a dictation")
check(engines(mlx) <= {None}, "MLX's review trace names no Metal engine")
check(not any("Metal" in line for line in worker.stderr), "the default never mentions the Metal engine")
mlx_footprint = worker.footprint()

loaded = worker.cleanup(cleanupBackend="metal")
check(loaded.get("cleanupBackend") == "metal" and loaded.get("cleanupFallback") is None, "cleanupBackend metal runs the Metal engine")
worker.dictate(short)  # warm
metal_footprint = worker.footprint()
check(metal_footprint < mlx_footprint - 0.8,
      f"one engine's weights at a time: {mlx_footprint:.2f} GB with MLX, {metal_footprint:.2f} GB with Metal")
metal = worker.dictate(short)
check(metal["text"] == mlx["text"], "Metal's cleaned text equals MLX's for this dictation")
check(engines(metal) == {"metal"}, "review trace has the Metal engine's rewrite" + (" and decisions" if choices(metal) else ""))
check(choices(metal) == choices(mlx), f"Dictionary decisions agree with MLX ({sum(len(c or []) for c in choices(metal))} choices)")
metal_long = worker.dictate(long, layout=True)
check(metal_long["text"] == mlx_long["text"], "two sentences with layout: the same text as MLX")
check(layout(metal_long) == layout(mlx_long) and all(s == "completed" and where == "local" for s, where, _ in layout(metal_long)),
      f"the layout pass runs on this Mac and agrees with MLX ({len(layout(metal_long))} passes)")

# Other Dictionary words make another reference line: it is prefilled, kept for the next dictation with
# the same words, and replaced when the words change back.
other = WORDS + ["Operator"]
prepared = worker.dictate(short, prepare=True, words=other)
check((prepared["prepared"] or {}).get("prefilled") is True, "prepareCleanup prefills a new reference line")
check(prepared["text"] == metal["text"], "a dictation with a prefilled reference gives the same text")
again = worker.dictate(short, prepare=True, words=other)
check((again["prepared"] or {}).get("prefilled") is False and again["text"] == metal["text"],
      "the next dictation with the same words reuses the line and gives the same text")
back = worker.dictate(short, prepare=True)
check((back["prepared"] or {}).get("prefilled") is True and back["text"] == metal["text"], "other words prefill again")

tail = worker.dictate(paused, prepare=True, tail=True)
check(tail["text"] == metal["text"], "a dictation with a pause before the stop gives the same text")
check(tail["tail"].get("passes", 0) >= 1 and tail["tail"].get("match") is True and tail["tail"].get("stopCleanupCalls") == 0,
      f"tail preparation cleaned in the silence and the stop made no cleanup call ({tail['tail'].get('passes', 0)} passes)")
flight = worker.dictate(paused, prepare=True, tail=True, stop_after=0.3 + len(first) / 16000 + 0.3)
check(flight["text"] == metal["text"], "a stop that arrives while a tail pass runs gives the same text")
check(worker.dictate(short)["text"] == metal["text"], "the dictation after the ended pass is whole")

speech = worker.load(cohereBackend="metal")
check(speech.get("cohereBackend") == "metal", "the Metal engine for Cohere Transcribe loads beside it")
both = worker.dictate(paused, prepare=True, tail=True)
check(bool(both["text"]) and engines(both) == {"metal"} and both["tail"].get("passes", 0) >= 1,
      f"both Metal engines and tail preparation together clean a dictation ({worker.footprint():.2f} GB)")
check(both["text"] == metal["text"], "and the text equals MLX's")
worker.load()

loaded = worker.cleanup()
check(loaded.get("cleanupBackend") == "mlx", "turning the opt-in off returns to MLX")
check(worker.dictate(short)["text"] == mlx["text"], "MLX cleans again after the change")
check(worker.footprint() > metal_footprint + 0.8, "the Metal engine's weights are gone and MLX's are back")
check(worker.close() == 0, "the worker exits cleanly")

# 3. Fallbacks.
worker = Worker(binary, OPERATOR_CLEANUP_BACKEND="metal")
worker.load()
loaded = worker.cleanup()
check(loaded.get("cleanupBackend") == "metal", "OPERATOR_CLEANUP_BACKEND=metal runs the Metal engine without the request's field")
for key, repo in (("gemma4-e2b", "models--mlx-community--gemma-4-e2b-it-4bit"), ("qwen35-4b", "models--mlx-community--Qwen3.5-4B-MLX-4bit")):
    if not cached(repo):
        print(f"skip {key} is not cached")
        continue
    loaded = worker.cleanup(model=key)
    check(loaded.get("cleanupBackend") == "mlx" and "E4B only" in (loaded.get("cleanupFallback") or ""), f"{key} falls back to MLX")
    check(bool(worker.dictate(short, model=key)["text"]), f"{key} cleans on MLX")
check(worker.close() == 0, "the worker exits cleanly")

worker = Worker(binary, OPERATOR_CLEANUP_BACKEND="mlx")
worker.load()
check(worker.cleanup(cleanupBackend="metal").get("cleanupBackend") == "mlx", "OPERATOR_CLEANUP_BACKEND=mlx overrides the request")
check(worker.close() == 0, "the worker exits cleanly")

with tempfile.TemporaryDirectory() as bare:
    shutil.copy2(binary, bare)
    for name in ("mlx.metallib", "cohere-kernels.metallib"):
        if (binary.parent / name).exists():
            os.symlink(binary.parent / name, Path(bare) / name)
    worker = Worker(Path(bare) / binary.name)
    worker.load(cohereBackend="metal")
    loaded = worker.cleanup(cleanupBackend="metal")
    check(loaded.get("cleanupBackend") == "mlx" and "kernels" in (loaded.get("cleanupFallback") or ""),
          "a worker without gemma-kernels.metallib falls back to MLX, with Cohere still on Metal")
    check(worker.dictate(short)["text"] == mlx["text"], "and cleans on MLX")
    check(worker.close() == 0, "the worker exits cleanly")

# 4. Dictionary decisions on each engine, one after the other (`operator-stt clean`, synthetic sentences):
#    the sounds-like decisions of the rewrite mode, and the decisions-only mode. Choices must agree.
LINES = [
    dict(text="we use quen for the cleanup and ask tory about the build", terms=["Qwen", "Tauri"], termFix=True),
    dict(text="open the towery app and check what quen wrote", terms=["Qwen", "Tauri"], termFix=True),
    dict(text="send the report to the team before friday", terms=["Qwen", "Tauri"], termFix=True),
    dict(text="the gemma model runs in the operator worker", terms=["Gemma", "Operator", "Qwen"], termFix=True),
]


def clean(backend, lines=LINES, **environment):
    data = Path(tempfile.mkdtemp(prefix="gemma4-metal-clean."))
    (data / "models").symlink_to(models)
    env = {k: v for k, v in os.environ.items() if not k.startswith("OPERATOR_")}
    env.update(OPERATOR_SPEECH_RESOURCES=str(ROOT / "whisper/Resources"), OPERATOR_CLEANUP_BACKEND=backend, **environment)
    out = subprocess.run([str(binary), "clean", str(data), CLEANUP], input="".join(json.dumps(l) + "\n" for l in lines), capture_output=True,
                         text=True, env=env, timeout=300).stdout
    shutil.rmtree(data, ignore_errors=True)
    events = [json.loads(l) for l in out.splitlines() if l.startswith("{")]
    return [e for e in events if e.get("type") == "loaded"], [e for e in events if e.get("type") == "cleaned"]


for mode, environment in (("sentence rewrite", dict(OPERATOR_QWEN_EDITS="off")), ("decisions only", {})):
    results = {}
    for backend in ("mlx", "metal"):
        loaded, results[backend] = clean(backend, **environment)
        check(len(loaded) == 1 and loaded[0].get("cleanupBackend") == backend and len(results[backend]) == len(LINES),
              f"{mode}: the {backend} engine answers every line")
    a, b = results["mlx"], results["metal"]
    picked = lambda rows: [(r.get("status"), r.get("applied"), r.get("decisions")) for r in rows]
    applied = sum(len(r.get("applied") or []) for r in b)
    check(picked(a) == picked(b), f"{mode}: Metal's Dictionary choices equal MLX's ({applied} terms applied)")
    check([r.get("text") for r in a] == [r.get("text") for r in b], f"{mode}: the cleaned text is the same")
    spread = [abs(x - y) for r, q in zip(a, b) for p, o in zip(r.get("probabilities") or [], q.get("probabilities") or []) for x, y in zip(p, o)]
    if spread:
        check(max(spread) < 0.08, f"{mode}: decision probabilities within {max(spread):.3f} of MLX's ({len(spread)} options)")

# A call that is ended while the decision prompt is prefilled keeps nothing of it: it has no answer,
# and the next lines build the prefix and decide as an undisturbed run does.
_, whole = clean("metal", OPERATOR_QWEN_EDITS="off")
_, ended = clean("metal", [dict(LINES[0], interruptAfter=1)] + LINES, OPERATOR_QWEN_EDITS="off")
check(len(ended) == len(LINES) + 1 and ended[0].get("status") == "timeout" and ended[0].get("passes", 0) == 0,
      "a decision call ended during its prefill has no answer from the model")
picked = lambda rows: [(r.get("status"), r.get("applied"), r.get("text")) for r in rows]
check(picked(ended[1:]) == picked(whole), "the calls after it decide and rewrite as an undisturbed run")

shutil.rmtree(scratch, ignore_errors=True)
print(f"{sum(checks)}/{len(checks)} checks passed")
sys.exit(0 if all(checks) else 1)
