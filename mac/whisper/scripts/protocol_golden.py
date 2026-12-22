"""End-to-end golden check for operator-stt over its protocol, with the model.

  python3 protocol_golden.py <clips dir> [--swift BIN]

<clips dir>: 16 kHz WAVs made with macOS `say` (deterministic on one macOS version). Operator's former Python worker (worker/runner.py, removed
after commit cd6351d, where this script could also record) ran these requests; its results are
frozen in whisper/Tests/Fixtures/python-protocol.json with each clip's SHA-256. This runs
operator-stt on the same requests and requires the same fields; clips whose bytes differ from
the recorded ones (another macOS voice) are skipped.
Cases: every clip in detect mode and with its fixed language (read from the file, as imports
are), dictionary names on *-names clips, OCR-like screen context on en-short, a
pause-transcription session (three phrases with pauses: prepare at each pause with the cut the
former silence check chose, then finish, then the whole recording), and an unknown language. The pause session is streamed over fd 3 in
operator-native's frame format, as recordings are since audio stopped going to disk; the Python
worker read the same samples from a WAV file, so this is the in-memory path's parity check.
Then stream checks: a recording transcribed from memory equals the same clip read from a file;
a replay (everything sent again, as after a worker restart) changes nothing; samples that
arrive after the request are waited for; a dropped or missing recording is an error.
The worker gets a temporary data folder whose models/ links to the installed app's cache.
Re-record before use: the public copy anonymized the expected text of the long English release clip
("on the laptop") and the *-names clips (the name "Dekkerse"); clips recorded from the old texts no
longer match it and are skipped by their SHA-256 or fail.
"""
import argparse, hashlib, json, os, struct, subprocess, sys, tempfile, threading, time, wave
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
GOLDEN = ROOT / "whisper/Tests/Fixtures/python-protocol.json"
MODELS = Path(os.environ.get("OPERATOR_DATA", Path.home() / "Library/Application Support/com.nckrtl.operator")) / "models"
DICTIONARY = ["Dekkerse", "Forksmith", "Laya", "Ghostty"]
SCREEN = ("Forksmith nightly fork sync | rooms-patches-0.0.44 | T3 Code (Alpha)\n"
          "The helper stops when the microphone changes; retry with the default input.\n"
          "staging-server build passed · idempotency key · pgbouncer · useState build_id v2")
FIELDS = ("type", "text", "message", "language", "vocabulary", "screenContext", "duration", "pauseTranscription",
          "prepared", "whole_text")

p = argparse.ArgumentParser()
p.add_argument("clips")
p.add_argument("--swift", default=str(ROOT / "src-tauri/binaries/operator-stt"))
args = p.parse_args()
clips = sorted(Path(args.clips).glob("*.wav"))
if not clips:
    sys.exit(f"no clips in {args.clips}")


def read_pcm(path):
    with wave.open(str(path)) as w:
        assert (w.getframerate(), w.getsampwidth(), w.getnchannels()) == (16000, 2, 1), path
        return w.readframes(w.getnframes())


def frame(kind, rid, offset, pcm=b""):
    """operator-native's audio frame (native/Sources/OperatorNative/AudioStream.swift)."""
    name = rid.encode()
    return bytes([kind, len(name)]) + name + struct.pack("<II", offset, len(pcm) // 2) + pcm


class Worker:
    def __init__(self, data):
        read_end, self.audio = os.pipe()
        # The worker's fd 3 is the audio pipe, as Rust sets it up.
        self.proc = subprocess.Popen([args.swift, data], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                     text=True, pass_fds=(read_end,), preexec_fn=lambda: os.dup2(read_end, 3))
        os.close(read_end)
        assert self.next()["type"] == "online"

    def stream(self, rid, pcm, start=0, chunk=16000):
        """Sends samples [start:] of a recording in 0.5 s frames."""
        for offset in range(start, len(pcm) // 2, chunk // 2):
            os.write(self.audio, frame(1, rid, offset, pcm[offset * 2:offset * 2 + chunk]))

    def drop(self, rid):
        os.write(self.audio, frame(2, rid, 0))

    def next(self):
        line = self.proc.stdout.readline()
        if not line:
            raise RuntimeError("worker exited")
        return json.loads(line)

    def send(self, request, until):
        self.proc.stdin.write(json.dumps(request) + "\n")
        self.proc.stdin.flush()
        while True:
            event = self.next()
            if event["type"] in until:
                return event

    def close(self):
        self.proc.stdin.close()
        self.proc.wait(timeout=30)


def requests():
    for clip in clips:
        language = clip.stem.split("-")[0]
        for mode in ("auto", "fixed"):
            if mode == "fixed" and language not in ("en", "nl", "de", "es", "fr"):
                continue
            request = {"action": "transcribe", "model": "whisper-turbo", "path": str(clip),
                       "language": "auto" if mode == "auto" else language, "dictionary": [], "context": ""}
            if clip.stem.endswith("-names"):
                request["dictionary"] = DICTIONARY
            if clip.stem == "en-short":
                request["context"], request["contextSource"] = SCREEN, "Screenshot OCR, nearest to caret"
            yield f"{clip.stem} {mode}", request


def keep(event):
    kept = {f: event[f] for f in FIELDS if f in event}
    # `silentTail` came with Silero's `speechEnd` (2026-10-01), after the Python worker: not compared.
    if isinstance(kept.get("pauseTranscription"), dict):
        kept["pauseTranscription"] = {k: v for k, v in kept["pauseTranscription"].items() if k != "silentTail"}
    return kept


def run(work):
    # Pause session: three phrases separated by 1.2 s of digital silence.
    session = Path(work) / "pause-session.wav"
    silence = b"\0\0" * int(16000 * 1.2)
    frames, pause_ends = b"", []
    phrases = [Path(args.clips) / f"{n}.wav" for n in ("en-long", "en-short", "en-names")]
    for i, phrase in enumerate(phrases):
        frames += read_pcm(phrase)
        if i < len(phrases) - 1:
            frames += silence
            pause_ends.append(len(frames) // 2 / 16000)
    with wave.open(str(session), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(frames)
    results = {}
    data = Path(work) / "data"
    data.mkdir()
    os.symlink(MODELS, data / "models")
    w = Worker(str(data))
    loaded = w.send({"action": "load", "model": "whisper-turbo"}, {"loaded", "error"})
    assert loaded["type"] == "loaded", loaded
    for name, request in requests():
        results[name] = keep(w.send({**request, "requestId": name}, {"result", "error"}))
    samples = len(frames) // 2
    for mode in ("auto", "en"):
        base = {"model": "whisper-turbo", "language": mode, "dictionary": DICTIONARY, "context": "", "requestId": f"session-{mode}"}
        # Stream up to each pause, then ask for it, like a recording in progress; the rest at stop.
        ready, sent, offset = [], 0, 0
        for end in pause_ends:
            upto = int(end * 16000)
            w.stream(base["requestId"], frames[:upto * 2], sent)
            sent = upto
            # The cut the former RMS check chose for these digital-silence pauses (350 ms before the
            # last whole 20 ms frame), now sent as operator-native's Silero hint does.
            cut = offset + (upto - offset) // 320 * 320 - 5600
            ready.append(w.send({**base, "action": "preparePause", "endSeconds": end, "cutSample": cut}, {"pauseReady"}))
            offset = round(ready[-1].get("preparedSeconds", 0) * 16000)
        w.stream(base["requestId"], frames, sent)
        final = keep(w.send({**base, "action": "transcribe", "pauseTranscription": True, "samples": samples}, {"result", "error"}))
        w.stream(f"whole-{mode}", frames)
        whole = w.send({**base, "action": "transcribe", "requestId": f"whole-{mode}", "samples": samples}, {"result", "error"})
        final["prepared"] = [r.get("preparedSeconds") for r in ready]
        final["whole_text"] = whole.get("text")
        results[f"pause-session {mode}"] = final
    bad = w.send({"action": "transcribe", "model": "whisper-turbo", "path": str(Path(args.clips) / "en-short.wav"),
                  "language": "xx", "requestId": "bad"}, {"result", "error"})
    results["unknown language"] = keep(bad)
    results["stream checks"] = stream_checks(w)
    w.close()
    return results


def stream_checks(w):
    """Problems with the in-memory path, beyond the golden cases."""
    problems = []
    clip = Path(args.clips) / "en-long.wav"
    pcm = read_pcm(clip)
    n = len(pcm) // 2
    base = {"action": "transcribe", "model": "whisper-turbo", "language": "auto", "dictionary": DICTIONARY}
    from_file = w.send({**base, "path": str(clip), "requestId": "file"}, {"result", "error"})
    # Everything twice with overlapping offsets, as a replay after a restart: nothing doubles.
    w.stream("memory", pcm)
    w.stream("memory", pcm, chunk=6000)
    from_memory = w.send({**base, "samples": n, "requestId": "memory"}, {"result", "error"})
    for field in ("text", "duration", "language"):
        if from_file.get(field) != from_memory.get(field):
            problems.append(f"memory {field} {from_memory.get(field)!r} != file {from_file.get(field)!r}")
    # The request may arrive before the last samples: the worker waits for them.
    w.stream("late", pcm[: n // 2 * 2])
    threading.Timer(1.0, lambda: w.stream("late", pcm, n // 2)).start()
    late = w.send({**base, "samples": n, "requestId": "late"}, {"result", "error"})
    if late.get("text") != from_file.get("text"):
        problems.append(f"late samples: {late}")
    # The finished transcription freed the session; so does a drop frame. Both are errors now.
    started = time.time()
    again = w.send({**base, "samples": n, "requestId": "memory"}, {"result", "error"})
    if again.get("type") != "error" or again.get("message") != "The recording did not reach the speech engine.":
        problems.append(f"freed session: {again}")
    if time.time() - started < 9:
        problems.append(f"missing audio did not wait 10 s ({time.time() - started:.1f} s)")
    # A recording without samples sends no frames: it is empty, without waiting.
    started = time.time()
    empty = w.send({**base, "samples": 0, "requestId": "empty"}, {"result", "error"})
    if empty.get("message") != "The recording is empty." or time.time() - started > 2:
        problems.append(f"empty recording: {empty}")
    w.stream("dropped", pcm)
    w.drop("dropped")
    time.sleep(0.5)  # frames and requests travel on separate pipes
    gone = w.send({**base, "samples": n, "requestId": "dropped"}, {"result", "error"})
    if gone.get("type") != "error":
        problems.append(f"dropped session: {gone}")
    return problems


hashes = {c.name: hashlib.sha256(c.read_bytes()).hexdigest() for c in clips}
with tempfile.TemporaryDirectory() as work:
    results = run(work)
golden = json.loads(GOLDEN.read_text())
changed = {name for name, digest in golden["clips"].items() if hashes.get(name) != digest}
depends = lambda case: {f"{case.split()[0]}.wav"} if not case.startswith(("pause", "unknown")) else \
    {"en-long.wav", "en-short.wav", "en-names.wav"}
problems, checked = list(results.pop("stream checks")), 0
for case, want in golden["cases"].items():
    if depends(case) & changed:
        continue
    got = results.get(case, {})
    checked += 1
    for field in FIELDS:
        if want.get(field) != got.get(field):
            problems.append(f"{case}: {field} = {json.dumps(got.get(field), ensure_ascii=False)[:300]}, "
                            f"golden {json.dumps(want.get(field), ensure_ascii=False)[:300]}")
if changed:
    print(f"protocol golden: skipped cases for {len(changed)} clips that differ from the recorded ones: {sorted(changed)}")
if problems:
    print("protocol golden FAILED:\n  " + "\n  ".join(problems))
    sys.exit(1)
print(f"protocol golden: {checked}/{len(golden['cases'])} cases identical to the Python worker's; stream checks passed")
