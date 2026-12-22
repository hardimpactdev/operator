"""operator-stt's model downloader against a local fake download server and fake Hugging Face.

Usage: python3 download_check.py <operator-stt binary>

One local HTTP server plays both sources: /mirror/models/<repo>/<revision>/<file> (the layout
scripts/publish-models.sh uploads to Operator's bucket) and /hub/<repo>/resolve/<revision>/<file>
(Hugging Face). A fake manifest pins three small files. Each case runs `operator-stt download`
in a fresh data folder and checks where every file came from, the Hugging Face cache layout, the
hash checks (a wrong file from either source is rejected), resume, retries and the error messages.
Also checks the bundled whisper/Resources/models.json.
"""
import hashlib, json, os, random, re, socket, socketserver, subprocess, sys, tempfile, threading
import http.server, time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
binary = sys.argv[1]
REPO, REV = "test-org/fake-model", "0123456789abcdef0123456789abcdef01234567"
rng = random.Random(7)
FILES = {
    "config.json": b'{"model_type": "fake"}\n',
    "sub/tokenizer.json": bytes(rng.randrange(256) for _ in range(40_000)),
    "model.safetensors": bytes(rng.randrange(256) for _ in range(3_000_000)),
}


def entry(path, body, lfs):
    sha = hashlib.sha256(body).hexdigest()
    git = hashlib.sha1(b"blob %d\0" % len(body) + body).hexdigest()
    return {"path": path, "size": len(body), "sha256": sha, "blob": sha if lfs else git}


ENTRIES = [entry(p, b, p.endswith(".safetensors") or p.startswith("sub/")) for p, b in FILES.items()]
MANIFEST = {"models": [{"key": "fake", "name": "Fake", "role": "speech", "repo": REPO, "revision": REV, "files": ENTRIES}]}


class State:
    """What the server does, per case: {(source, file): behavior}. Behaviors: missing, corrupt,
    longer, error (503), cut (close after 1 MB on the first request), norange."""
    plan = {}
    log = []
    served = {}
    lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        m = re.fullmatch(r"/mirror/models/(.+?)/(.+?)/([0-9a-f]{40})/(.+)", self.path) or None
        if m:
            source, repo, rev, path = "mirror", f"{m[1]}/{m[2]}", m[3], m[4]
        else:
            m = re.fullmatch(r"/hub/(.+?)/(.+?)/resolve/([0-9a-f]{40})/(.+)", self.path)
            if not m:
                return self.reply(404, b"")
            source, repo, rev, path = "hub", f"{m[1]}/{m[2]}", m[3], m[4]
        rng_header = self.headers.get("Range")
        with State.lock:
            State.log.append((source, path, rng_header))
            count = State.served.get((source, path), 0)
            State.served[(source, path)] = count + 1
        behavior = State.plan.get((source, path))
        if repo != REPO or rev != REV or path not in FILES or behavior == "missing":
            return self.reply(404, b"not found")
        if behavior == "error":
            return self.reply(503, b"busy")
        body = FILES[path]
        if behavior == "corrupt":
            body = bytes(b ^ 0xFF for b in body)
        if behavior == "longer":
            body = body + b"extra"
        start = 0
        if rng_header and behavior != "norange":
            start = int(re.fullmatch(r"bytes=(\d+)-", rng_header)[1])
        self.send_response(206 if start else 200)
        self.send_header("Content-Length", str(len(body) - start))
        if start:
            self.send_header("Content-Range", f"bytes {start}-{len(body) - 1}/{len(body)}")
        self.end_headers()
        if behavior == "cut" and count == 0:
            self.wfile.write(body[start:start + 1_000_000])
            self.wfile.flush()
            self.connection.shutdown(socket.SHUT_RDWR)
            self.close_connection = True
            return
        self.wfile.write(body[start:])

    def reply(self, status, body):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
threading.Thread(target=server.serve_forever, daemon=True).start()
port = server.server_address[1]
MIRROR, HUB = f"http://127.0.0.1:{port}/mirror", f"http://127.0.0.1:{port}/hub"
closed = socket.socket()
closed.bind(("127.0.0.1", 0))
DEAD = f"http://127.0.0.1:{closed.getsockname()[1]}"  # a free port: connection refused
closed.close()
problems = []
work = Path(tempfile.mkdtemp(prefix="operator-download-check-"))
manifest_path = work / "models.json"
manifest_path.write_text(json.dumps(MANIFEST))


def run(name, plan=None, mirror=MIRROR, hub=HUB, data=None, env=None, manifest=manifest_path, key="fake"):
    State.plan = plan or {}
    State.log, State.served = [], {}
    data = data or work / name
    environment = {**os.environ, "OPERATOR_SPEECH_RESOURCES": str(ROOT / "whisper/Resources"),
                   "OPERATOR_TEST_RETRY_DELAY": "0.05", "HF_ENDPOINT": hub, **(env or {})}
    environment.pop("OPERATOR_MODEL_BASE_URL", None)
    if mirror is not None:
        environment["OPERATOR_MODEL_BASE_URL"] = mirror
    started = time.monotonic()
    proc = subprocess.run([binary, "download", str(data), key, "--manifest", str(manifest)],
                          capture_output=True, text=True, timeout=120, env=environment)
    events = [json.loads(line) for line in proc.stdout.splitlines()]
    if os.environ.get("VERBOSE"):
        print(f"{name}: {time.monotonic() - started:.1f} s, exit {proc.returncode}, {State.log}\n  {proc.stderr.strip()}\n  {events[-1]}")
    return proc, events, data, list(State.log)


def check(name, condition, detail=""):
    if not condition:
        problems.append(f"{name}: {detail}")


def sources(log):
    """Which source finally served each file (the last request for it)."""
    return {path: source for source, path, _ in log}


def layout_ok(name, data):
    cache = data / "models/huggingface/hub" / ("models--" + REPO.replace("/", "--"))
    for e in ENTRIES:
        blob = cache / "blobs" / e["blob"]
        link = cache / "snapshots" / REV / e["path"]
        check(name, blob.is_file() and blob.read_bytes() == FILES[e["path"]], f"blob for {e['path']}")
        check(name, link.is_symlink() and link.resolve() == blob.resolve(), f"snapshot link for {e['path']}")
    leftovers = list((cache / "blobs").glob("*.incomplete"))
    check(name, not leftovers, f"partial files left: {leftovers}")


# 1. Everything from the mirror; Hugging Face is never asked.
proc, events, data, log = run("mirror")
check("mirror", proc.returncode == 0 and events[-1]["type"] == "downloaded", proc.stdout + proc.stderr)
check("mirror", set(sources(log).values()) == {"mirror"} and len(log) == 3, log)
check("mirror", events[-1].get("path", "").endswith(f"snapshots/{REV}"), events[-1])
check("mirror", events[0] == {"type": "progress", "bytes": 0, "totalBytes": sum(map(len, FILES.values()))}, events[0])
layout_ok("mirror", data)

# 2. A complete cache downloads nothing.
proc, events, _, log = run("mirror", data=data)
check("cached", proc.returncode == 0 and not log, log)

# 3. No base URL (the default build), a trailing slash, an address that is not http(s).
for name, mirror in [("hub only", None), ("empty base", ""), ("ftp base", "ftp://example.com")]:
    proc, events, data, log = run(name.replace(" ", "-"), mirror=mirror)
    check(name, proc.returncode == 0 and set(sources(log).values()) == {"hub"}, log)
    layout_ok(name, data)
proc, events, data, log = run("slash", mirror=MIRROR + "/")
check("trailing slash", proc.returncode == 0 and set(sources(log).values()) == {"mirror"}, log)

# 4. A file missing on the mirror comes from Hugging Face; the others from the mirror.
proc, events, data, log = run("missing", {("mirror", "model.safetensors"): "missing"})
check("missing", proc.returncode == 0 and sources(log) == {"config.json": "mirror", "sub/tokenizer.json": "mirror", "model.safetensors": "hub"}, log)
layout_ok("missing", data)

# 5. A damaged file on the mirror (right size, wrong bytes) is rejected; Hugging Face's is kept.
proc, events, data, log = run("corrupt", {("mirror", "model.safetensors"): "corrupt"})
check("corrupt mirror", proc.returncode == 0 and sources(log)["model.safetensors"] == "hub", log)
check("corrupt mirror", "checksum mismatch" in proc.stderr, proc.stderr)
layout_ok("corrupt mirror", data)

# 6. A wrong length is rejected before the transfer; so is a damaged Hugging Face file.
proc, events, data, log = run("longer", {("mirror", "sub/tokenizer.json"): "longer"})
check("longer", proc.returncode == 0 and sources(log)["sub/tokenizer.json"] == "hub", log)
layout_ok("longer", data)
proc, events, data, log = run("corrupt-hub", {("hub", "model.safetensors"): "corrupt"}, mirror=None)
check("corrupt hub", proc.returncode == 1 and "was damaged" in events[-1].get("message", ""), events[-1:])

# 7. Damaged on both: nothing damaged is kept, the message says so.
proc, events, data, log = run("both-corrupt", {("mirror", "model.safetensors"): "corrupt", ("hub", "model.safetensors"): "corrupt"})
message = events[-1].get("message", "")
check("both corrupt", proc.returncode == 1 and "damaged on every download server" in message, message)
cache = data / "models/huggingface/hub" / ("models--" + REPO.replace("/", "--"))
model = next(e for e in ENTRIES if e["path"] == "model.safetensors")
check("both corrupt", not (cache / "blobs" / model["blob"]).exists() and not (cache / "snapshots" / REV / "model.safetensors").exists(), "a damaged file was kept")

# 8. An unreachable mirror: tried for the first file only, then Hugging Face for all.
proc, events, data, log = run("dead", mirror=DEAD)
check("dead mirror", proc.returncode == 0 and set(sources(log).values()) == {"hub"}, log)
check("dead mirror", proc.stderr.count("Operator's download server failed") == 1 and "retrying" not in proc.stderr, proc.stderr)
layout_ok("dead mirror", data)

# 9. Both failing: a plain message naming both. Hugging Face, the last source, is retried.
proc, events, data, log = run("all-dead", mirror=DEAD, hub=DEAD)
message = events[-1].get("message", "")
check("all unreachable", proc.returncode == 1 and "from any download server (Operator's download server: Could not connect" in message
      and proc.stderr.count("retrying") == 3, message + proc.stderr)

plan = {(s, p): "error" for s in ("mirror", "hub") for p in FILES}
proc, events, data, log = run("both-down", plan)
message = events[-1].get("message", "")
check("both down", proc.returncode == 1 and message.startswith("Could not download the speech model from any download server")
      and "Operator's download server: error 503" in message and "Hugging Face: error 503" in message, message)
check("both down", len([1 for s, p, _ in log if p == "config.json"]) == 8, f"{len(log)} requests, want 4 tries per source")

# 10. Resume: a partial file continues with a Range request, from the mirror.
data = work / "resume"
cache = data / "models/huggingface/hub" / ("models--" + REPO.replace("/", "--"))
(cache / "blobs").mkdir(parents=True)
(cache / "blobs" / (model["blob"] + ".incomplete")).write_bytes(FILES["model.safetensors"][:1_200_000])
proc, events, data, log = run("resume", data=data)
check("resume", proc.returncode == 0 and ("mirror", "model.safetensors", "bytes=1200000-") in log, log)
check("resume", any(e["type"] == "progress" and e["bytes"] >= 1_200_000 for e in events[:1]), events[:1])
layout_ok("resume", data)

# 11. A partial file from a damaged source: the resumed file fails its hash, so it starts over.
data = work / "bad-partial"
cache = data / "models/huggingface/hub" / ("models--" + REPO.replace("/", "--"))
(cache / "blobs").mkdir(parents=True)
(cache / "blobs" / (model["blob"] + ".incomplete")).write_bytes(b"\0" * 1_200_000)
proc, events, data, log = run("bad-partial", data=data)
tries = [r for s, p, r in log if p == "model.safetensors"]
check("bad partial", proc.returncode == 0 and tries == ["bytes=1200000-", None], tries)
layout_ok("bad partial", data)

# 12. A connection cut mid-file: the retry resumes where it stopped, from the same server.
proc, events, data, log = run("cut", {("mirror", "model.safetensors"): "cut"})
tries = [(s, r) for s, p, r in log if p == "model.safetensors"]
check("cut", proc.returncode == 0 and len(tries) == 2 and tries[0] == ("mirror", None) and tries[1][0] == "mirror"
      and re.fullmatch(r"bytes=[1-9]\d*-", tries[1][1] or ""), tries)
layout_ok("cut", data)

# 13. A server that ignores Range: the download starts over and still verifies.
data = work / "norange"
cache = data / "models/huggingface/hub" / ("models--" + REPO.replace("/", "--"))
(cache / "blobs").mkdir(parents=True)
(cache / "blobs" / (model["blob"] + ".incomplete")).write_bytes(FILES["model.safetensors"][:500_000])
proc, events, data, log = run("norange", {("mirror", "model.safetensors"): "norange"}, data=data)
check("no range", proc.returncode == 0 and "does not resume" in proc.stderr, proc.stderr)
layout_ok("no range", data)

# 14. Not enough disk: a plain message, nothing requested.
proc, events, data, log = run("disk", env={"OPERATOR_TEST_FREE_BYTES": "1000"})
message = events[-1].get("message", "")
check("disk", proc.returncode == 1 and message.startswith("Not enough free disk space") and not log, message)

# 15. A damaged manifest is refused.
bad = json.loads(json.dumps(MANIFEST))
bad["models"][0]["files"][0]["sha256"] = "abc"
(work / "bad.json").write_text(json.dumps(bad))
proc, events, data, log = run("bad-manifest", manifest=work / "bad.json")
check("bad manifest", proc.returncode == 1 and "invalid" in events[-1].get("message", "") and not log, events[-1:])

# 16. The bundled manifest: every model Operator offers, well formed, Hugging Face's cache names.
bundled = json.loads((ROOT / "whisper/Resources/models.json").read_text())
keys = [m["key"] for m in bundled["models"]]
check("bundled manifest", keys == ["whisper-turbo", "qwen35-4b", "gemma4-e4b", "gemma4-e2b", "cohere-transcribe", "cohere-transcribe-nano"], keys)
for m in bundled["models"]:
    for f in m["files"]:
        ok = re.fullmatch(r"[0-9a-f]{64}", f["sha256"]) and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", f["blob"]) and f["size"] > 0
        check("bundled manifest", ok and (len(f["blob"]) == 40 or f["blob"] == f["sha256"]), f"{m['key']}/{f['path']}")
proc = subprocess.run([binary, "download", str(work / "unknown"), "nope"], capture_output=True, text=True, timeout=30,
                      env={**os.environ, "OPERATOR_SPEECH_RESOURCES": str(ROOT / "whisper/Resources")})
check("bundled manifest", "Unknown model: nope" in proc.stdout, proc.stdout)

server.shutdown()
subprocess.run(["rm", "-rf", str(work)])
if problems:
    print("download check FAILED:\n  " + "\n  ".join(map(str, problems)))
    sys.exit(1)
print("download check: mirror first, Hugging Face fallback, hash rejection on both, resume, retries, layout and messages as expected")
