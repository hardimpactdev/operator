#!/usr/bin/env python3
"""The opt-in Metal engine for Cohere Transcribe, through operator-stt's protocol.

    python3 cohere_metal_check.py <operator-stt> <models dir> <wav>

Needs the cached Cohere Transcribe 2 models (Full, and Nano for its fallback check), a synthetic
16 kHz mono 16-bit WAV of 5 to 25 s, and an isolated data folder (made here). It never downloads.
It prints checks and numbers only, never transcript text. Run it alone on the GPU.

  1. Default: `load` without `cohereBackend` runs MLX and does not load the Metal engine.
  2. `cohereBackend: "metal"`: the same worker changes engine (one set of weights), transcribes,
     records the review trace, verifies a live pass's draft at Stop, survives a Stop that
     interrupts a live pass, and is as fast after 3 s of idle.
  3. Fallback to MLX: Nano, and a worker without cohere-kernels.metallib. OPERATOR_COHERE_BACKEND.
"""
import json, os, queue, shutil, struct, subprocess, sys, tempfile, threading, time, wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
binary, models, clip = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve()
with wave.open(str(clip)) as w:
    assert (w.getframerate(), w.getsampwidth(), w.getnchannels()) == (16000, 2, 1), "need 16 kHz mono 16-bit"
    pcm = w.readframes(w.getnframes())
checks = []


def check(ok, what):
    checks.append(ok)
    print(("ok   " if ok else "FAIL ") + what, flush=True)


class Worker:
    def __init__(self, binary, **environment):
        self.data = Path(tempfile.mkdtemp(prefix="cohere-metal-check."))
        (self.data / "models").symlink_to(models)
        env = {k: v for k, v in os.environ.items() if not k.startswith("OPERATOR_")}
        env.update(OPERATOR_SPEECH_RESOURCES=str(ROOT / "whisper/Resources"), OPERATOR_MODEL_BASE_URL="http://127.0.0.1:9",
                   HF_ENDPOINT="http://127.0.0.1:9", OPERATOR_SELF_PASS="off", **environment)
        read, self.audio = os.pipe()
        self.p = subprocess.Popen([str(binary), str(self.data)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  text=True, bufsize=1, env=env, pass_fds=(read,), preexec_fn=lambda: os.dup2(read, 3))
        os.close(read)
        self.events, self.stderr = queue.Queue(), []
        threading.Thread(target=lambda: [self.events.put(json.loads(line)) for line in self.p.stdout], daemon=True).start()
        threading.Thread(target=lambda: self.stderr.extend(self.p.stderr), daemon=True).start()
        self.until("online")

    def send(self, **request):
        self.p.stdin.write(json.dumps(request) + "\n")
        self.p.stdin.flush()

    def until(self, kind, request=None, collect=None):
        while True:
            event = self.events.get(timeout=120)
            if event["type"] == "reviewStage" and collect is not None:
                collect.append(event["evidence"])
            if event["type"] == kind and (request is None or event.get("requestId") == request):
                return event
            if event["type"] == "error" and kind != "error":
                raise AssertionError(event.get("message"))

    def load(self, model="cohere-transcribe", **fields):
        self.send(action="load", model=model, detector="none", voiceCommands=False, **fields)
        return self.until("loaded")

    def transcribe(self, request, trace=None, **fields):
        started = time.monotonic()
        self.send(action="transcribe", model="cohere-transcribe", language="en", path=str(clip), cleanupEnabled=False, postProcessing="none",
                  requestId=request, **fields)
        result = self.until("result", request, trace)
        return result["text"], (time.monotonic() - started) * 1000

    def stream(self, request):
        name = request.encode()
        for at in range(0, len(pcm), 16000):
            part = pcm[at:at + 16000]
            packet = memoryview(bytes([1, len(name)]) + name + struct.pack("<II", at // 2, len(part) // 2) + part)
            while packet:
                packet = packet[os.write(self.audio, packet):]

    def footprint(self):
        out = subprocess.run(["footprint", str(self.p.pid)], capture_output=True, text=True).stdout
        line = next(l for l in out.splitlines() if "phys_footprint:" in l)
        value, unit = line.split(":")[1].split()[:2]
        return float(value) * {"KB": 1e-6, "MB": 1e-3, "GB": 1.0}[unit]

    def close(self):
        self.p.stdin.close()
        self.p.wait(timeout=20)
        os.close(self.audio)
        shutil.rmtree(self.data, ignore_errors=True)
        return self.p.returncode


# 1 and 2: one worker, MLX by default, then Metal, then MLX again.
worker = Worker(binary)
loaded = worker.load()
check(loaded.get("cohereBackend") == "mlx" and loaded.get("cohereFallback") is None, "default load runs MLX")
reference, _ = worker.transcribe("mlx-1")
check(bool(reference), "MLX transcribes")
mlx_footprint = worker.footprint()
check(not any("Metal" in line for line in worker.stderr), "the default never mentions the Metal engine")

loaded = worker.load(cohereBackend="metal")
check(loaded.get("cohereBackend") == "metal" and loaded.get("cohereFallback") is None, "cohereBackend metal runs the Metal engine")
trace = []
text, _ = worker.transcribe("metal-1", trace)
check(text == reference, "Metal's text equals MLX's for this clip")
stages = {e.get("stage"): e for e in trace}
check(stages.get("cohereChunk", {}).get("engine") == "metal" and stages.get("recognition", {}).get("engine") == "metal",
      "review trace has the Metal engine's chunk and recognition stages")
metal_footprint = worker.footprint()
check(metal_footprint < mlx_footprint + 0.6, f"one engine's weights at a time: {mlx_footprint:.2f} GB with MLX, {metal_footprint:.2f} GB with Metal")

# A live pass, then Stop: the Stop pass verifies the live pass's tokens.
base = dict(model="cohere-transcribe", language="en", dictionary=[], context="", postProcessing="none", cleanupEnabled=False, pauseTranscription=True)
worker.stream("live")
trace = []
part = len(pcm) // 2 * 6 // 10  # a live pass over the first 60%, inside the open window
worker.send(action="preparePause", requestId="live", cutSample=part, endSeconds=part / 16000, **base)
worker.until("pauseReady", "live", trace)
worker.send(action="transcribe", requestId="live", samples=len(pcm) // 2, **base)
final = worker.until("result", "live", trace)
drafted = [e for e in trace if e.get("stage") == "recognition" and e.get("draftTokens", 0) > 0]
check(bool(final["text"]), "a dictation with a live pass gives text")
check(bool(drafted) and all(e["draftAccepted"] > 0 for e in drafted),
      "the next pass verified the live pass's draft: " + ", ".join(f"{e['draftAccepted']}/{e['draftTokens']} tokens kept" for e in drafted))

# Stop arrives while a live pass decodes: the pass is interrupted, the dictation still finishes, the next request is whole.
worker.stream("stop")
worker.send(action="preparePause", requestId="stop", cutSample=len(pcm) // 2, endSeconds=len(pcm) / 32000, sentenceCut=True, **base)
time.sleep(0.01)
worker.send(action="transcribe", requestId="stop", samples=len(pcm) // 2, **base)
worker.until("pauseReady", "stop")
stopped = worker.until("result", "stop")
check(bool(stopped["text"]), "a Stop during a live pass still gives the dictation")
after, warm = worker.transcribe("metal-2")
check(after == reference, "the request after the interrupted pass is whole")

# 3 s of idle must not cost a wiring stall (the residency request is renewed every second).
times = [worker.transcribe(f"warm-{i}")[1] for i in range(3)]
time.sleep(3)
idle = worker.transcribe("idle")[1]
check(idle < min(times) + 60, f"after 3 s idle: {idle:.0f} ms against {min(times):.0f} ms back to back")

loaded = worker.load()
check(loaded.get("cohereBackend") == "mlx", "turning the opt-in off returns to MLX")
check(worker.transcribe("mlx-2")[0] == reference, "MLX transcribes again after the change")
check(worker.footprint() < mlx_footprint + 0.6, "the Metal engine's weights are gone")
check(worker.close() == 0, "the worker exits cleanly")

# 3. Fallbacks.
worker = Worker(binary, OPERATOR_COHERE_BACKEND="metal")
loaded = worker.load()
check(loaded.get("cohereBackend") == "metal", "OPERATOR_COHERE_BACKEND=metal runs the Metal engine without the load field")
loaded = worker.load(model="cohere-transcribe-nano")
check(loaded.get("cohereBackend") == "mlx" and "Full only" in (loaded.get("cohereFallback") or ""), "Nano falls back to MLX")
worker.send(action="transcribe", model="cohere-transcribe-nano", language="en", path=str(clip), cleanupEnabled=False, postProcessing="none", requestId="nano")
check(bool(worker.until("result", "nano")["text"]), "Nano transcribes on MLX")
check(worker.close() == 0, "the worker exits cleanly")

with tempfile.TemporaryDirectory() as bare:
    shutil.copy2(binary, bare)
    os.symlink(binary.parent / "mlx.metallib", Path(bare) / "mlx.metallib")
    worker = Worker(Path(bare) / binary.name)
    loaded = worker.load(cohereBackend="metal")
    check(loaded.get("cohereBackend") == "mlx" and "kernels" in (loaded.get("cohereFallback") or ""), "a worker without cohere-kernels.metallib falls back to MLX")
    check(worker.transcribe("bare")[0] == reference, "and transcribes on MLX")
    check(worker.close() == 0, "the worker exits cleanly")

print(f"{sum(checks)}/{len(checks)} checks passed")
sys.exit(0 if all(checks) else 1)
