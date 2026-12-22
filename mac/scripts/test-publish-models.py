#!/usr/bin/env python3
"""scripts/publish-models.sh against a local fake R2 (S3 API), public address and Hugging Face.

Usage: python3 scripts/test-publish-models.py [--bash <bash>]

Nothing leaves this Mac. The fake S3 server accepts a PUT only with a SigV4 Authorization header
for the test key that signs x-amz-content-sha256, and only when that header equals the body's
SHA-256 (as R2 checks it). Cases: dry runs (no credentials, read-only HEADs), the first upload
from a local hub cache and from Hugging Face, a second run that uploads nothing, a wrong object in
the bucket, a damaged local copy, a damaged Hugging Face file, --verify-all, and that the secret
never appears in the output.
"""
import hashlib, json, os, re, socketserver, subprocess, sys, tempfile, threading
import http.server
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
bash = sys.argv[sys.argv.index("--bash") + 1] if "--bash" in sys.argv else "bash"
REPO, REV, BUCKET = "test-org/tiny", "89abcdef0123456789abcdef0123456789abcdef", "test-bucket"
KEY_ID, SECRET = "TESTKEYID", "s3cr3t-never-printed"
FILES = {"config.json": b'{"a": 1}\n', "model.safetensors": os.urandom(200_000)}
entries = [{"path": p, "size": len(b), "sha256": hashlib.sha256(b).hexdigest(),
            "blob": hashlib.sha256(b).hexdigest()} for p, b in FILES.items()]
manifest = {"models": [{"key": "tiny", "name": "Tiny", "role": "speech", "repo": REPO, "revision": REV, "files": entries}]}


class World:
    bucket = {}  # key -> (body, sha meta)
    log = []
    hub_corrupt = False
    lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", headers=None, head=False):
        self.send_response(status)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if not head:
            self.wfile.write(body)

    def object(self, key, head):
        if key not in World.bucket:
            return self.reply(404, b"NoSuchKey", head=head)
        body, sha = World.bucket[key]
        rng = self.headers.get("Range")
        if rng and not head:
            a, b = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", rng).groups())
            part = body[a:b + 1]
            return self.reply(206, part, {"Content-Range": f"bytes {a}-{a + len(part) - 1}/{len(body)}", "x-amz-meta-sha256": sha})
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("x-amz-meta-sha256", sha)
        self.end_headers()
        if not head:
            self.wfile.write(body)

    def signed(self):
        auth = self.headers.get("Authorization", "")
        m = re.match(r"AWS4-HMAC-SHA256 Credential=([^/]+)/\d{8}/auto/s3/aws4_request, SignedHeaders=([^,]+), Signature=[0-9a-f]{64}$", auth)
        return bool(m) and m[1] == KEY_ID and "x-amz-content-sha256" in m[2].split(";")

    def route(self, head=False):
        with World.lock:
            World.log.append((self.command, self.path))
        if self.path.startswith(f"/s3/{BUCKET}/"):
            if not self.signed():
                return self.reply(403, b"SignatureDoesNotMatch", head=head)
            return self.object(self.path[len(f"/s3/{BUCKET}/"):], head)
        if self.path.startswith("/public/"):
            return self.object(self.path[len("/public/"):], head)
        m = re.fullmatch(r"/hub/(.+)/resolve/([0-9a-f]{40})/(.+)", self.path)
        if m and m[1] == REPO and m[3] in FILES and not head:
            body = FILES[m[3]]
            return self.reply(200, bytes(b ^ 1 for b in body) if World.hub_corrupt else body)
        self.reply(404, b"", head=head)

    def do_GET(self):
        self.route()

    def do_HEAD(self):
        self.route(head=True)

    def do_PUT(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        with World.lock:
            World.log.append(("PUT", self.path))
        if not self.path.startswith(f"/s3/{BUCKET}/") or not self.signed():
            return self.reply(403, b"SignatureDoesNotMatch")
        if self.headers.get("x-amz-content-sha256") != hashlib.sha256(body).hexdigest():
            return self.reply(400, b"XAmzContentSHA256Mismatch")
        World.bucket[self.path[len(f"/s3/{BUCKET}/"):]] = (body, self.headers.get("x-amz-meta-sha256", ""))
        self.reply(200)


server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{server.server_address[1]}"
work = Path(tempfile.mkdtemp(prefix="operator-publish-test-"))
(work / "models.json").write_text(json.dumps(manifest))
credentials = work / "credentials"
credentials.write_text(f"# test\nexport R2_ACCOUNT_ID=acct\nR2_ACCESS_KEY_ID={KEY_ID}\nR2_SECRET_ACCESS_KEY=\"{SECRET}\"\nR2_BUCKET='{BUCKET}'\n"
                       f"R2_ENDPOINT={base}/s3\nR2_PUBLIC_BASE={base}/public\n")
credentials.chmod(0o600)
cache = work / "hub"
snapshot = cache / f"models--{REPO.replace('/', '--')}" / "snapshots" / REV
snapshot.mkdir(parents=True)
(snapshot / "config.json").write_bytes(FILES["config.json"])  # model.safetensors comes from "Hugging Face"
problems = []


def publish(*args, creds=True, public="file"):
    """public: "file" (R2_PUBLIC_BASE from the credentials + the prefix), "env" (MODEL_BASE_URL), "none"."""
    World.log = []
    env = {k: v for k, v in os.environ.items() if not k.startswith("R2_") and k != "MODEL_BASE_URL"}
    env.update({"HF_ENDPOINT": f"{base}/hub", "R2_CREDENTIALS": str(credentials if creds else work / "none"),
                "OPERATOR_PUBLISH_STAGING": str(work / "staging")})
    if public == "env":
        env["MODEL_BASE_URL"] = f"{base}/public/operator/"
    if public == "none":
        credentials.write_text(re.sub(r"R2_PUBLIC_BASE=.*\n", "", credentials.read_text()))
    proc = subprocess.run([bash, str(ROOT / "scripts/publish-models.sh"), "--manifest", str(work / "models.json"),
                           "--source", str(cache), *args], capture_output=True, text=True, timeout=120, env=env)
    out = proc.stdout + proc.stderr
    if os.environ.get("VERBOSE"):
        print(f"$ publish-models.sh {' '.join(args)} -> {proc.returncode}\n{out}")
    if SECRET in out:
        problems.append(f"the secret appeared in the output of {args}")
    return proc.returncode, out, list(World.log)


def check(name, ok, detail):
    if not ok:
        problems.append(f"{name}: {detail}")


puts = lambda log: [p for m, p in log if m == "PUT"]
key = lambda path: f"operator/models/{REPO}/{REV}/{path}"

code, out, log = publish("--dry-run", creds=False)
check("dry run without credentials", code == 0 and not log and "would download it from Hugging Face" in out and out.count("would upload") == 2, out)
code, out, log = publish("--dry-run")
check("dry run", code == 0 and all(m == "HEAD" for m, _ in log) and len(log) == 2 and "bucket: missing" in out, (out, log))
check("dry run", not (work / "staging").exists(), "a dry run downloaded files")

code, out, log = publish()
check("first upload", code == 0 and sorted(puts(log)) == sorted(f"/s3/{BUCKET}/{key(p)}" for p in FILES) and "Done: 2 uploaded" in out, (out, log))
check("first upload", all(World.bucket[key(p)] == (b, hashlib.sha256(b).hexdigest()) for p, b in FILES.items()), "bucket content")
check("first upload", any(m == "GET" and p.startswith("/public/operator/models/") for m, p in log), "not verified through the public address")
check("first upload", f"public address: {base}/public/operator" in out, out)
check("first upload", f"local copy: {snapshot}/config.json" in out, out)
check("first upload", not list((work / "staging").rglob("model.safetensors")), "the staged download was kept")

code, out, log = publish()
check("second run", code == 0 and not puts(log) and "Done: 0 uploaded (0.0 kB), 2 already present." in out, out)
check("second run", "Hugging Face" not in out and all(m == "HEAD" for m, _ in log), "files already in the bucket need no local copy")

World.bucket[key("model.safetensors")] = (b"short", "x" * 64)
code, out, log = publish("--keep")
check("wrong object", code == 0 and puts(log) == [f"/s3/{BUCKET}/{key('model.safetensors')}"] and "bucket: different" in out, out)
check("wrong object", World.bucket[key("model.safetensors")][0] == FILES["model.safetensors"], "not replaced")

code, out, log = publish("--verify-all")
check("verify all", code == 0 and not puts(log) and out.count("verified through public") == 2, out)

code, out, log = publish("--verify-all", public="env")
check("verify through MODEL_BASE_URL", code == 0 and out.count("verified through public") == 2, out)
code, out, log = publish("--verify-all", public="none")
check("verify through S3", code == 0 and out.count("verified through s3") == 2, out)

(snapshot / "config.json").write_bytes(b'{"a": 2}\n')  # a damaged local copy is not used
del World.bucket[key("config.json")]
code, out, log = publish()
check("damaged local copy", code == 0 and "downloading from Hugging Face" in out and World.bucket[key("config.json")][0] == FILES["config.json"], out)

for path in FILES:
    World.bucket.pop(key(path), None)
for staged in (work / "staging").rglob("*"):
    if staged.is_file():
        staged.unlink()
World.hub_corrupt = True
code, out, log = publish()
check("damaged Hugging Face file", code != 0 and "does not match the manifest" in out and not puts(log), out)
World.hub_corrupt = False

code, out, log = publish("--model", "nope")
check("unknown model", code != 0 and "unknown model nope" in out, out)

server.shutdown()
subprocess.run(["rm", "-rf", str(work)])
if problems:
    print("publish-models test FAILED:\n  " + "\n  ".join(map(str, problems)))
    sys.exit(1)
print("publish-models test: dry runs, upload, idempotent rerun, repair, verification and secret handling as expected")
