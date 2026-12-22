"""operator-stt's protocol without a model: events, errors and field names.

Usage: python3 protocol_smoke.py <operator-stt binary>
Uses an empty data folder and an unreachable Hugging Face endpoint, so `load` must fail with
the download error (after its "Loading" progress event). Then post-processing: an unknown
cleanup model, and a cleanup model download from a slow local server that fails, during which
the worker must keep answering.
"""
import http.server, json, os, socketserver, subprocess, sys, tempfile, threading, time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
binary = sys.argv[1]
with tempfile.TemporaryDirectory() as data:
    requests = [
        {"action": "ping"},
        {"action": "nonsense", "requestId": "x"},
        {"action": "transcribe", "model": "whisper-turbo", "path": "/nope.wav", "requestId": "t"},
        {"action": "preparePause", "model": "whisper-turbo", "path": "/nope.wav", "requestId": "p", "endSeconds": 5, "cutSample": 74400},
        {"action": "load", "model": "other"},
        {"action": "load", "model": "whisper-turbo"},
        {"action": "discardPauses", "requestId": "p"},
        # Without a loaded cleanup model, preparing a dictation's reference line is silent.
        {"action": "prepareCleanup", "requestId": "c", "postProcessing": "qwen35-4b", "dictionary": ["Qwen"], "context": ""},
        {"action": "unload"},
    ]
    stdin = "".join(json.dumps(r) + "\n" for r in requests) + "not json\n"
    env = {**os.environ, "OPERATOR_SPEECH_RESOURCES": str(ROOT / "whisper/Resources"), "HF_ENDPOINT": "http://127.0.0.1:9"}
    proc = subprocess.run([binary, data], input=stdin, capture_output=True, text=True, timeout=60, env=env)
    events = [json.loads(line) for line in proc.stdout.splitlines()]
types = [e["type"] for e in events]
# The download's first progress event names the size from the bundled model list.
expected = ["online", "online", "error", "error", "pauseReady", "error", "progress", "progress", "error", "unloaded", "error"]
manifest = json.loads((ROOT / "whisper/Resources/models.json").read_text())
turbo = sum(f["size"] for f in manifest["models"][0]["files"])
problems = []
if types != expected:
    problems.append(f"events {types}, want {expected}")
else:
    if events[2] != {"type": "error", "message": "Unknown action", "requestId": "x"}:
        problems.append(f"unknown action: {events[2]}")
    if events[3]["message"] != "Load the selected model before transcribing." or events[3]["requestId"] != "t":
        problems.append(f"transcribe before load: {events[3]}")
    if events[4]["requestId"] != "p" or not events[4].get("message"):
        problems.append(f"preparePause failure must be a pauseReady with a message: {events[4]}")
    if events[5]["message"] != "Unknown model: other" or events[5]["requestId"] is not None:
        problems.append(f"unknown model: {events[5]}")
    if events[7].get("bytes") != 0 or events[7].get("totalBytes") != turbo:
        problems.append(f"the download must announce its size first: {events[7]}")
    if not events[8]["message"].startswith("Could not download the speech model"):
        problems.append(f"missing model without network must report the download failure: {events[8]}")
if proc.returncode != 0:
    problems.append(f"exit code {proc.returncode}")


class Slow(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        time.sleep(2)
        self.send_response(503)
        self.end_headers()

    def log_message(self, *args):
        pass


# Not HTTPServer: its server_bind looks up the host name, which can stall for half a minute.
server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Slow)
server.daemon_threads = True
threading.Thread(target=server.serve_forever, daemon=True).start()
with tempfile.TemporaryDirectory() as data:
    env = {**os.environ, "OPERATOR_SPEECH_RESOURCES": str(ROOT / "whisper/Resources"), "HF_ENDPOINT": f"http://127.0.0.1:{server.server_address[1]}"}
    worker = subprocess.Popen([binary, data], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)

    def send(request):
        worker.stdin.write(json.dumps(request) + "\n")
        worker.stdin.flush()

    def until(kind, limit=30):
        deadline = time.monotonic() + limit
        seen = []
        while time.monotonic() < deadline:
            event = json.loads(worker.stdout.readline())
            seen.append(event)
            if event["type"] == kind:
                return event, seen
        return None, seen

    until("online")
    send({"action": "loadCleanup", "model": "other"})
    event, _ = until("cleanupError")
    if not event or event.get("message") != "Unknown cleanup model: other":
        problems.append(f"unknown cleanup model: {event}")
    started = time.monotonic()
    send({"action": "loadCleanup", "model": "qwen35-4b"})
    send({"action": "ping"})
    event, seen = until("online")
    if not event or time.monotonic() - started > 1.5 or any(e["type"] == "cleanupError" for e in seen):
        problems.append(f"the worker did not answer during the cleanup model download: {seen}")
    event, seen = until("cleanupError")
    if not event or not event.get("message", "").startswith("Could not download the cleanup model") or event.get("model") != "qwen35-4b":
        problems.append(f"failed cleanup model download: {seen}")
    send({"action": "unloadCleanup"})
    event, seen = until("cleanupUnloaded")
    if not event:
        problems.append(f"unloadCleanup: {seen}")
    worker.stdin.close()
    worker.wait(timeout=10)
server.shutdown()
if problems:
    print("whisper protocol smoke FAILED:\n  " + "\n  ".join(problems) + "\n" + proc.stderr[-2000:])
    sys.exit(1)
print(f"whisper protocol smoke: {len(events)} events as expected; post-processing download keeps the worker responsive")
