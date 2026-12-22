"""The Operator server's protocol with stub models (no GPU, no torch): auth, audio sessions, waits,
prefixes and decisions, and the OpenAI-compatible endpoint (needs ffmpeg).
Run: uv run --with websockets --with numpy --with aiohttp python3 server/engine/test_protocol.py
"""
import asyncio
import json
import struct
import sys
import time
from pathlib import Path
from unittest.mock import patch

import numpy as np
from websockets.asyncio.client import connect
from websockets.exceptions import InvalidStatus

sys.path.insert(0, str(Path(__file__).parent))
from operator_server import server as protocol  # noqa: E402
from operator_server.common import choose, prefix_hash  # noqa: E402

TOKEN = "t" * 64


class StubDecider:
    def __init__(self, key):
        self.pin = type("Pin", (), {"key": key})()
        self.prefixes = {}

    def tokens(self):
        return {"<|im_start|>": 1, "0": 15}

    def add_prefix(self, ids):
        digest = prefix_hash(ids)
        self.prefixes[digest] = list(ids)
        return digest

    def decide(self, digest, ids, items, threshold):
        return [1 for _ in items], [[0.2, 0.8] for _ in items]

    def rewrite(self, digest, ids, limit, stop, drafts=None, width=None):
        # Echoes the input up to a stop id or the limit, so a test sees what arrived.
        out = []
        for token in ids:
            if token in stop or len(out) == limit:
                break
            out.append(token)
        return out


class StubModels:
    """Answers from the audio itself, so a test sees exactly which samples arrived."""

    def __init__(self):
        self.detect_calls = 0
        self.cleanup_calls = 0
        self.deciders = {"qwen35-4b": StubDecider("qwen35-4b"), "qwen35-9b": StubDecider("qwen35-9b")}
        self.transcribed = []  # the length of each transcribed clip, in order
        self.delay = 0.0  # seconds each transcription takes (a slow GPU)

    def decider(self, key):
        self.cleanup_calls += 1
        return self.deciders[key or "qwen35-4b"]

    def sync(self):
        pass

    def transcribe(self, audio, language):
        return f"{language}:{len(audio)}:{int(round(float(audio.sum()) * 32768))}"

    def transcribe_auto(self, audio, language):
        self.transcribed.append(len(audio))
        if self.delay:
            time.sleep(self.delay)
        return self.transcribe(audio, language or "nl"), language or "nl"

    def detect(self, audio):
        self.detect_calls += 1
        return {"en": 0.75, "nl": 0.25, "count": len(audio)}



def frame(kind, sid, offset, samples=()):
    name = sid.encode()
    return bytes([kind, len(name)]) + name + struct.pack("<II", offset, len(samples)) + np.asarray(samples, dtype="<i2").tobytes()


failures = 0


def check(condition, message):
    global failures
    if not condition:
        failures += 1
        print(f"FAIL: {message}")


async def main():
    pause_checks()
    closing_checks()
    protocol.AUDIO_WAIT = 0.3
    # The old single token in the data folder becomes the first client.
    import tempfile
    from operator_server.clients import ClientStore
    data = Path(tempfile.mkdtemp())
    (data / "token").write_text(TOKEN + "\n")
    store = ClientStore(data)
    check([c.name for c in store.clients.values()] == ["First client"], f"migration: {[c.name for c in store.clients.values()]}")
    check(oct((data / "clients.json").stat().st_mode & 0o777) == "0o600", "clients.json is 0600")
    check(TOKEN not in (data / "clients.json").read_text(), "clients.json holds no token")
    server = protocol.OperatorServer(StubModels(), store, "stub", "a" * 64)
    async with protocol.serve(server.handler, "127.0.0.1", 0, process_request=server.process_request, max_size=16 << 20) as running:
        port = running.sockets[0].getsockname()[1]
        url = f"ws://127.0.0.1:{port}"

        # Auth and paths.
        for headers, path, status in [({}, "/v1", 401), ({"Authorization": "Bearer wrong"}, "/v1", 401),
                                      ({"Authorization": f"Bearer {TOKEN}"}, "/other", 404)]:
            try:
                async with connect(url + path, additional_headers=headers):
                    check(False, f"{path} {headers} connected")
            except InvalidStatus as error:
                check(error.response.status_code == status, f"{path}: {error.response.status_code} != {status}")

        async with connect(url + "/v1", additional_headers={"Authorization": f"Bearer {TOKEN}"}) as ws:
            ready = json.loads(await ws.recv())
            check(ready["type"] == "ready" and ready["protocol"] == 1 and ready["server"] == "stub" and ready["models"]["decisions"] == ["qwen35-4b", "qwen35-9b"], f"ready: {ready}")
            rid = 0

            async def ask(body):
                nonlocal rid
                rid += 1
                await ws.send(json.dumps({"id": rid, **body}))
                while True:
                    reply = json.loads(await ws.recv())
                    if reply.get("id") == rid:
                        return reply

            samples = np.arange(-500, 500, dtype=np.int16)
            await ws.send(frame(1, "a", 0, samples[:600]))
            # A replay from 0 and an overlapping frame add only what is new.
            await ws.send(frame(1, "a", 0, samples[:600]))
            await ws.send(frame(1, "a", 400, samples[400:1000]))
            # A frame after a gap is ignored; a session that starts later than 0 too.
            await ws.send(frame(1, "a", 2000, samples[:10]))
            await ws.send(frame(1, "late", 5, samples[:10]))
            reply = await ask({"type": "transcribe", "audio": {"session": "a", "start": 100, "end": 900}, "language": "nl"})
            check(reply.get("text") == f"nl:800:{int(samples[100:900].sum())}", f"transcribe: {reply}")

            # Mac fixed-English requests already name the language. Speech-only requests must
            # never call detection or a cleanup model, for live windows or the final decode.
            before = (server.models.detect_calls, server.models.cleanup_calls)
            for end in (600, 1000):
                reply = await ask({"type": "transcribe", "audio": {"session": "a", "start": 0, "end": end}, "language": "en"})
                check(reply.get("text") == f"en:{end}:{int(samples[:end].sum())}", f"fixed English: {reply}")
            check((server.models.detect_calls, server.models.cleanup_calls) == before,
                  "fixed English with cleanup Off invokes only speech transcription")

            # A request waits for samples still on their way.
            async def later():
                await asyncio.sleep(0.1)
                await ws.send(frame(1, "a", 1000, samples[:200]))
            asyncio.create_task(later())
            reply = await ask({"type": "transcribe", "audio": {"session": "a", "start": 0, "end": 1200}, "language": "auto"})
            check(reply.get("text") == f"auto:1200:{int(samples[:1000].sum() + samples[:200].sum())}", f"transcribe auto waited: {reply}")
            # Mac builds from before Transcribe 2 still send detect (with Whisper's "frames"): Cohere's
            # language probabilities answer it, in the shape they read.
            reply = await ask({"type": "detect", "audio": {"session": "a", "start": 0, "end": 1200}, "frames": 1000})
            check(reply.get("type") == "result" and reply.get("probabilities") == {"en": 0.75, "nl": 0.25, "count": 1200},
                  f"detect for older Macs: {reply}")
            reply = await ask({"type": "transcribe", "audio": {"session": "a", "start": 0, "end": 5000}, "language": "en"})
            check(reply.get("code") == "audio-missing", f"missing audio: {reply}")
            reply = await ask({"type": "transcribe", "audio": {"session": "late", "start": 0, "end": 5}, "language": "en"})
            check(reply.get("code") == "audio-missing", f"late session: {reply}")
            await ws.send(frame(2, "a", 0))
            reply = await ask({"type": "transcribe", "audio": {"session": "a", "start": 0, "end": 10}, "language": "en"})
            check(reply.get("code") == "audio-missing", f"dropped session: {reply}")

            # A replay at the cap costs no samples. One new sample poisons the session
            # until an explicit drop, including requests for its previously valid prefix.
            with patch.object(protocol, "MAX_SESSION_SAMPLES", 4):
                ref = {"session": "limited", "start": 0, "end": 4}
                request = {"type": "transcribe", "audio": ref, "language": "en"}
                await ws.send(frame(1, "limited", 0, [1, 2, 3]))
                await ws.send(frame(1, "limited", 2, [3, 4]))
                await ws.send(frame(1, "limited", 0, [1, 2, 3, 4]))
                check((await ask(request)).get("text") == "en:4:10", "exactly the limit with overlap")
                await ws.send(frame(1, "limited", 3, [4, 5]))
                await ws.send(frame(1, "limited", 0, [1, 2, 3, 4]))
                check((await ask(request)).get("code") == "too-long", "no truncated transcription")
                await ws.send(frame(2, "limited", 0))
                await ws.send(frame(1, "limited", 0, [1, 2, 3, 4]))
                check((await ask(request)).get("text") == "en:4:10", "new recording after drop")
                await ws.send(frame(2, "limited", 0))

            # Decisions: the prefix first, checked against the server's tokenizer.
            reply = await ask({"type": "decide", "prefix": prefix_hash([1, 2, 3]), "input": [4], "items": [{"forced": [5], "allowed": [15, 16]}]})
            check(reply.get("code") == "unknown-prefix", f"unknown prefix: {reply}")
            reply = await ask({"type": "prefix", "ids": [1, 2, 3], "tokens": {"<|im_start|>": 2}})
            check(reply.get("code") == "tokenizer", f"tokenizer mismatch: {reply}")
            reply = await ask({"type": "prefix", "ids": [1, 2, 3], "tokens": {"<|im_start|>": 1, "0": 15}})
            check(reply.get("prefix") == prefix_hash([1, 2, 3]), f"prefix: {reply}")
            reply = await ask({"type": "decide", "prefix": reply["prefix"], "input": [4], "threshold": 0.3,
                               "items": [{"forced": [5], "allowed": [15, 16]}, {"forced": [6], "allowed": [15, 16]}]})
            check(reply.get("choices") == [1, 1] and reply.get("model") == "qwen35-4b", f"decide: {reply}")
            # Another decision model: its own prefixes.
            reply = await ask({"type": "decide", "model": "qwen35-9b", "prefix": prefix_hash([1, 2, 3]), "input": [4], "items": [{"forced": [5], "allowed": [15, 16]}]})
            check(reply.get("code") == "unknown-prefix", f"9b without its prefix: {reply}")
            await ask({"type": "prefix", "model": "qwen35-9b", "ids": [1, 2, 3], "tokens": {"0": 15}})
            reply = await ask({"type": "decide", "model": "qwen35-9b", "prefix": prefix_hash([1, 2, 3]), "input": [4], "items": [{"forced": [5], "allowed": [15, 16]}]})
            check(reply.get("model") == "qwen35-9b", f"9b decide: {reply}")
            # Rewrite: the same prefixes; greedy tokens until a stop id or the limit.
            reply = await ask({"type": "rewrite", "prefix": prefix_hash([9, 9]), "input": [4], "limit": 8, "stop": [7]})
            check(reply.get("code") == "unknown-prefix", f"rewrite without its prefix: {reply}")
            reply = await ask({"type": "prefix", "ids": [1, 2, 3], "tokens": {"<|im_start|>": 1}})
            reply = await ask({"type": "rewrite", "prefix": reply["prefix"], "input": [4, 5, 6, 7, 8], "limit": 8, "stop": [7]})
            check(reply.get("tokens") == [4, 5, 6] and reply.get("model") == "qwen35-4b", f"rewrite: {reply}")
            reply = await ask({"type": "rewrite", "prefix": prefix_hash([1, 2, 3]), "input": [4, 5, 6], "limit": 2, "stop": []})
            check(reply.get("tokens") == [4, 5], f"rewrite limit: {reply}")
            reply = await ask({"type": "decide", "model": "qwen99", "prefix": "x", "input": [4], "items": []})
            check(reply.get("code") == "unknown-model", f"unknown model: {reply}")
            reply = await ask({"type": "nonsense"})
            check(reply.get("code") == "unknown-request", f"unknown request: {reply}")
            check((await ask({"type": "ping"}))["type"] == "result", "ping")

        # Clients and the admin API, while the WebSocket server still runs.
        await admin_checks(server, url)

    # The OpenAI-compatible endpoint (Diction's app and gateway): any audio ffmpeg reads.
    await openai_checks(server)

    # The GPU watchdog: a stuck call or a CUDA error ends the process; running out of memory does not.
    await watchdog_checks(store)

    # Signed-in devices (tokens drd_…, checked with the platform): one dictation per user, usage.
    await device_checks(store)

    # Cancel and disconnect: calls whose caller left never reach the GPU; pings answer while it works.
    await cancel_checks(store)

    # Shared helpers: the Swift client computes the same prefix key (whisper/Tests/Checks.swift).
    check(prefix_hash([1, 2, 3]) == "4636993d3e1da4e9d6b8f87b79e8f7c6", f"prefix hash {prefix_hash([1, 2, 3])}")
    check(choose([0.5, 0.3, 0.2], 0.3) == 1 and choose([0.8, 0.1, 0.1], 0.3) == 0 and choose([0.4, 0.25, 0.35], 0.3) == 2 and choose([1.0], 0.3) == 0, "choose")
    print("Operator server protocol checks:", "FAILED" if failures else "passed")
    sys.exit(1 if failures else 0)


async def device_checks(store):
    from aiohttp import web
    from operator_server.platform import Platform
    admin = "a" * 64
    devices = {"drd_nick_mac": (1, "Nick's MacBook"), "drd_nick_phone": (2, "Nick's iPhone")}
    usage = []

    async def authenticate(request):
        if request.headers.get("Authorization") != f"Bearer {admin}":
            return web.json_response({}, status=401)
        found = devices.get((await request.json())["token"])
        if found is None:
            return web.json_response({"error": "unknown_token"}, status=404)
        return web.json_response({"device_id": found[0], "name": found[1], "user_id": 7, "user": "Nick", "team_id": 3, "team": "Acme"})

    async def record(request):
        usage.extend((await request.json())["items"])
        return web.json_response({"ok": True})

    app = web.Application()
    app.router.add_post("/internal/devices/authenticate", authenticate)
    app.router.add_post("/internal/devices/usage", record)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0)
    await site.start()
    platform_url = f"http://127.0.0.1:{runner.addresses[0][1]}"

    server = protocol.OperatorServer(StubModels(), store, "stub", admin, Platform(platform_url, admin))
    async with protocol.serve(server.handler, "127.0.0.1", 0, process_request=server.process_request, max_size=16 << 20) as running:
        url = f"ws://127.0.0.1:{running.sockets[0].getsockname()[1]}/v1"
        try:
            async with connect(url, additional_headers={"Authorization": "Bearer drd_wrong"}):
                check(False, "an unknown device token connected")
        except InvalidStatus as error:
            check(error.response.status_code == 401, f"unknown device token: {error.response.status_code}")

        async with connect(url, additional_headers={"Authorization": "Bearer drd_nick_mac"}) as mac, \
                   connect(url, additional_headers={"Authorization": "Bearer drd_nick_phone"}) as phone:
            ready = json.loads(await mac.recv())
            await phone.recv()
            check(ready["client"] == "Nick's MacBook" and ready["user"] == "Nick" and ready["team"] == "Acme", f"device ready: {ready}")

            async def send(ws, body):
                await ws.send(json.dumps(body))

            async def reply(ws, timeout):
                return json.loads(await asyncio.wait_for(ws.recv(), timeout))

            audio = lambda sid: {"session": sid, "start": 0, "end": 4}
            # The Mac's dictation takes the maintainer's turn; the phone's waits until the Mac drops its session.
            await mac.send(frame(1, "m1", 0, [100, 200, 300, 400]))
            await send(mac, {"id": 1, "type": "transcribe", "audio": audio("m1"), "language": "auto"})
            check((await reply(mac, 2))["type"] == "result", "the Mac's transcription runs")
            await phone.send(frame(1, "p1", 0, [5, 6, 7, 8]))
            await send(phone, {"id": 1, "type": "transcribe", "audio": audio("p1"), "language": "en"})
            try:
                early = await reply(phone, 0.4)
                check(False, f"the phone did not wait for the Mac's dictation: {early}")
            except TimeoutError:
                pass
            await mac.send(frame(2, "m1", 0))
            answered = await reply(phone, 2)
            check(answered["type"] == "result" and answered["text"].startswith("en:4"), f"the phone's turn after the drop: {answered}")

            # A dictation that goes quiet gives up the turn after DICTATION_IDLE.
            protocol.DICTATION_IDLE = 0.3
            await mac.send(frame(1, "m2", 0, [1, 2, 3, 4]))
            await send(mac, {"id": 2, "type": "transcribe", "audio": audio("m2"), "language": "auto"})
            await reply(mac, 2)
            await send(phone, {"id": 2, "type": "transcribe", "audio": audio("p1"), "language": "en"})
            check((await reply(phone, 3))["type"] == "result", "an idle dictation gives up its turn")
            protocol.DICTATION_IDLE = 15.0

            await server.platform.flush()
            by_device = {}
            for item in usage:
                entry = by_device.setdefault(item["device_id"], [0, 0.0])
                entry[0] += item["dictations"]
                entry[1] += item["audio_seconds"]
            check(by_device.get(2, [0])[0] == 2 and by_device.get(1, [0, 0])[0] == 2 and by_device[1][1] > 0,
                  f"usage per device: {by_device}")

            # A signed-in device streams on the OpenAI-compatible port too (the iPhone app), in its
            # user's turn: the open dictations end first.
            await mac.send(frame(2, "m2", 0))
            await phone.send(frame(2, "p1", 0))
            from operator_server import openai_api
            stream_runner = await openai_api.start(server, "127.0.0.1", 0)
            import aiohttp
            async with aiohttp.ClientSession() as http:
                async with http.ws_connect(f"ws://127.0.0.1:{stream_runner.addresses[0][1]}/v1/stream",
                                           headers={"Authorization": "Bearer drd_nick_mac"}) as ws:
                    await ws.receive_json(timeout=2)
                    await ws.send_bytes(np.array([1, 2, 3, 4], dtype="<i2").tobytes())
                    await ws.send_json({"type": "stop", "samples": 4, "language": "en"})
                    streamed = await ws.receive_json(timeout=2)
                    check(streamed["type"] == "result" and streamed["text"] == "" and streamed["language"] == "en", f"device silent stream: {streamed}")
            await stream_runner.cleanup()
            usage.clear()
            await server.platform.flush()
            check([(u["device_id"], u["dictations"]) for u in usage] == [(1, 1)], f"a streamed dictation counts: {usage}")

            # Signed out on the platform: the token stops at once and the connection closes.
            del devices["drd_nick_phone"]
            from operator_server import admin_api
            admin_runner = await admin_api.start(server, "127.0.0.1", 0)
            import aiohttp
            async with aiohttp.ClientSession() as http:
                async with http.post(f"http://127.0.0.1:{admin_runner.addresses[0][1]}/admin/devices/2/disconnect",
                                     headers={"Authorization": f"Bearer {admin}"}) as r:
                    check(r.status == 200, f"disconnect: {r.status}")
            try:
                await asyncio.wait_for(phone.recv(), 2)
                check(False, "the signed-out phone stayed connected")
            except Exception:
                pass
            await admin_runner.cleanup()
        try:
            async with connect(url, additional_headers={"Authorization": "Bearer drd_nick_phone"}):
                check(False, "a signed-out device connected again")
        except InvalidStatus as error:
            check(error.response.status_code == 401, f"signed-out device: {error.response.status_code}")
    await server.platform.http().close()
    await runner.cleanup()


async def watchdog_checks(store):
    import time as clock
    protocol.GPU_STUCK, protocol.GPU_PROBE, protocol.WATCH_EVERY = 0.3, 0.2, 0.05

    def fresh():
        server = protocol.OperatorServer(StubModels(), store, "stub", "a" * 64)
        server.exits = []
        server.exit = server.exits.append
        return server

    def raiser(error):
        def fn():
            raise error
        return fn

    # Call stats: the second of two calls at once waits for the first; probes and failures count right.
    import time as clock
    server = fresh()
    await asyncio.gather(server.run(clock.sleep, 0.2), server.run(clock.sleep, 0.2))
    rows = {row["kind"]: row for row in server.stats.summary()}
    check(rows["sleep"]["calls"] == 2 and rows["sleep"]["wait_ms"]["p95"] >= 150 and rows["sleep"]["run_ms"]["p50"] >= 150, f"queue wait: {rows}")
    await server.probe()
    try:
        await server.run(raiser(ValueError("bad input")))
    except ValueError:
        pass
    rows = {row["kind"]: row for row in server.stats.summary()}
    check("<lambda>" not in rows and "probe" not in rows and rows["fn"]["errors"] == 1 and rows["fn"]["run_ms"] is None, f"probe and errors: {rows}")

    # Idle: the watchdog probes the GPU and stays quiet.
    server = fresh()
    probes = []
    server.models.probe = lambda: probes.append(1)
    watcher = asyncio.create_task(server.watch_gpu())
    await asyncio.sleep(0.5)
    check(probes and not server.exits and server.health() is None, f"idle probe: {probes} {server.exits}")
    watcher.cancel()

    # A call that hangs: /health reports it, then the watchdog exits.
    server = fresh()
    watcher = asyncio.create_task(server.watch_gpu())
    hung = asyncio.create_task(server.run(clock.sleep, 0.8))
    await asyncio.sleep(0.6)
    check(server.health() and "has run for" in server.health(), f"stuck health: {server.health()}")
    check(server.exits and "has run for" in server.exits[0], f"stuck exit: {server.exits}")
    watcher.cancel()
    await hung

    class OutOfMemoryError(RuntimeError):
        pass

    # Out of memory: the request fails, the server stays.
    server = fresh()
    try:
        await server.run(raiser(OutOfMemoryError("CUDA out of memory. Tried to allocate 2.00 GiB")))
    except OutOfMemoryError:
        pass
    check(server.health() is None, f"out of memory is not fatal: {server.health()}")

    # A CUDA error: fatal.
    try:
        await server.run(raiser(RuntimeError("CUDA error: an illegal memory access was encountered")))
    except RuntimeError:
        pass
    watcher = asyncio.create_task(server.watch_gpu())
    await asyncio.sleep(0.15)
    check(server.exits and "GPU failed: RuntimeError: CUDA error" in server.exits[0], f"CUDA error exit: {server.exits}")
    watcher.cancel()


class GatedModels(StubModels):
    """A transcribe that holds the GPU thread until the test opens the gate, and counts what ran."""

    def __init__(self):
        super().__init__()
        import threading
        self.gate = threading.Event()
        self.started = threading.Event()
        self.ran = []

    def transcribe(self, audio, language):
        self.ran.append(language)
        self.started.set()
        self.gate.wait(5)
        return super().transcribe(audio, language)


async def cancel_checks(store):
    import time as clock
    models = GatedModels()
    server = protocol.OperatorServer(models, store, "stub", "a" * 64)
    async with protocol.serve(server.handler, "127.0.0.1", 0, process_request=server.process_request, max_size=16 << 20) as running:
        url = f"ws://127.0.0.1:{running.sockets[0].getsockname()[1]}/v1"
        auth = {"Authorization": f"Bearer {TOKEN}"}
        samples = np.arange(0, 1600, dtype=np.int16)

        async def replies(ws, wanted, timeout):
            """Replies by id until every wanted id arrived or `timeout` passed."""
            got = {}
            end = asyncio.get_running_loop().time() + timeout
            while not wanted <= set(got):
                left = end - asyncio.get_running_loop().time()
                if left <= 0:
                    break
                try:
                    reply = json.loads(await asyncio.wait_for(ws.recv(), left))
                except TimeoutError:
                    break
                got[reply.get("id")] = reply
            return got

        def job(rid, language):
            return json.dumps({"id": rid, "type": "transcribe", "audio": {"session": "c", "start": 0, "end": 1600}, "language": language})

        # A cancel drops a queued call: it never runs, sends no answer, and the next call does not wait for it.
        async with connect(url, additional_headers=auth) as ws:
            json.loads(await ws.recv())
            await ws.send(frame(1, "c", 0, samples))
            await ws.send(job(1, "en"))
            await asyncio.get_running_loop().run_in_executor(None, models.started.wait, 2)
            await ws.send(job(2, "de"))
            # Pings answer on the event loop while the GPU thread is busy.
            began = clock.monotonic()
            await ws.send(json.dumps({"id": 3, "type": "ping"}))
            got = await replies(ws, {3}, 1.0)
            check(3 in got and clock.monotonic() - began < 0.2, f"ping while the GPU works: {got} {clock.monotonic() - began:.3f}s")
            await ws.send(json.dumps({"type": "cancel", "call": 2}))
            # Unknown and finished ids are ignored.
            await ws.send(json.dumps({"type": "cancel", "call": 99}))
            await ws.send(json.dumps({"type": "cancel"}))
            await asyncio.sleep(0.05)
            models.gate.set()
            got = await replies(ws, {1, 2}, 0.5)
            check(got.get(1, {}).get("text", "").startswith("en:1600"), f"the running call still answers: {got}")
            check(2 not in got and models.ran == ["en"], f"the cancelled call never ran: {got} {models.ran}")
            await ws.send(job(4, "nl"))
            got = await replies(ws, {4}, 1.0)
            check(got.get(4, {}).get("text", "").startswith("nl:1600") and models.ran == ["en", "nl"], f"after a cancel: {got} {models.ran}")
            # Finished and cancelled requests leave no bookkeeping behind (an id can be reused).
            await asyncio.sleep(0.02)
            live = [c for group in server.live.values() for c in group]
            check(len(live) == 1 and not live[0].tasks and not live[0].cancelled, f"cancel bookkeeping: {[(c.tasks, c.cancelled) for c in live]}")

        # A disconnect: the queued call of a caller that left is skipped, the next connection is served at once.
        models.gate.clear(); models.started.clear(); models.ran.clear()
        skipped = server.skipped
        ws = await connect(url, additional_headers=auth)
        json.loads(await ws.recv())
        await ws.send(frame(1, "c", 0, samples))
        await ws.send(job(1, "en"))
        await asyncio.get_running_loop().run_in_executor(None, models.started.wait, 2)
        await ws.send(job(2, "de"))
        await asyncio.sleep(0.05)
        await ws.close()
        for _ in range(50):
            if not any(server.live.values()):
                break
            await asyncio.sleep(0.01)
        check(not any(server.live.values()), f"connection closed: {server.live}")
        models.gate.set()
        async with connect(url, additional_headers=auth) as ws:
            json.loads(await ws.recv())
            await ws.send(frame(1, "c", 0, samples))
            await ws.send(job(1, "nl"))
            got = await replies(ws, {1}, 1.0)
            check(got.get(1, {}).get("text", "").startswith("nl:1600"), f"after a disconnect: {got}")
        check(models.ran == ["en", "nl"], f"the left caller's queued call never ran: {models.ran}")

    # run(): a dead caller's call is skipped before the GPU; a live one runs.
    gone = protocol.OperatorServer(StubModels(), store, "stub", "a" * 64)
    ran = []
    try:
        await gone.run(ran.append, 1, alive=lambda: False)
        check(False, "a call without a caller ran")
    except protocol.Skipped:
        pass
    await gone.run(ran.append, 2, alive=lambda: True)
    check(ran == [2] and gone.skipped == 1 and [r["kind"] for r in gone.stats.summary()] == ["append"], f"skipped: {ran} {gone.skipped}")


async def openai_checks(server):
    import io, subprocess, wave
    import aiohttp
    from operator_server import openai_api
    runner = await openai_api.start(server, "127.0.0.1", 0)
    port = runner.addresses[0][1]
    url = f"http://127.0.0.1:{port}"
    samples = (np.sin(np.arange(16000) / 16000 * 440 * 6.283) * 8000).astype("<i2")
    buffer = io.BytesIO()
    with wave.open(buffer, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(samples.tobytes())
    wav = buffer.getvalue()
    # The same second as m4a (AAC), as an iPhone records.
    import tempfile, os
    with tempfile.TemporaryDirectory() as tmp:
        open(f"{tmp}/a.wav", "wb").write(wav)
        subprocess.run(["ffmpeg", "-loglevel", "error", "-i", f"{tmp}/a.wav", "-c:a", "aac", f"{tmp}/a.m4a"], check=True)
        m4a = open(f"{tmp}/a.m4a", "rb").read()
    async with aiohttp.ClientSession() as session:
        def form(data, name, **fields):
            f = aiohttp.FormData()
            f.add_field("file", data, filename=name)
            for k, v in fields.items(): f.add_field(k, v)
            return f
        auth = {"Authorization": f"Bearer {TOKEN}"}
        async with session.post(f"{url}/v1/audio/transcriptions", data=form(wav, "a.wav")) as r:
            check(r.status == 401, f"openai without key: {r.status}")
        async with session.post(f"{url}/v1/audio/transcriptions", data=form(wav, "a.wav", language="en"), headers=auth) as r:
            body = await r.json()
            check(r.status == 200 and body["text"].startswith("en:16000:"), f"openai wav: {r.status} {body}")
        async with session.post(f"{url}/v1/audio/transcriptions", data=form(m4a, "a.m4a", response_format="verbose_json"), headers=auth) as r:
            body = await r.json()
            check(r.status == 200 and body["language"] == "nl" and abs(body["duration"] - 1) < 0.1, f"openai m4a verbose: {r.status} {body}")
        async with session.post(f"{url}/v1/audio/transcriptions", data=form(wav, "a.wav", response_format="text", language="de"), headers=auth) as r:
            check(r.status == 200 and (await r.text()).startswith("de:"), f"openai text: {r.status}")
        async with session.post(f"{url}/v1/audio/transcriptions", data=form(b"not audio", "a.wav"), headers=auth) as r:
            check(r.status == 400, f"openai bad audio: {r.status}")
        # 1. A real 486 ms word, cropped tightly, reaches the model.
        three = (Path(__file__).parent / "fixtures" / "three-jackson.wav").read_bytes()
        server.models.transcribed.clear()
        async with session.post(f"{url}/v1/audio/transcriptions", data=form(three, "three.wav", language="en"), headers=auth) as r:
            body = await r.json()
            check(r.status == 200 and body["text"].startswith("en:") and len(server.models.transcribed) == 1,
                  f"1. a real short word is transcribed: {body} {server.models.transcribed}")
        silent = bytearray(wav)
        silent[-len(samples) * 2:] = bytes(len(samples) * 2)
        for language in ("en", "nl"):
            async with session.post(f"{url}/v1/audio/transcriptions", data=form(bytes(silent), "silence.wav", language=language), headers=auth) as r:
                body = await r.json()
                check(r.status == 200 and body["text"] == "", f"silent upload stays empty: {body}")
        async with session.get(f"{url}/v1/models", headers=auth) as r:
            check(r.status == 200 and (await r.json())["data"][0]["id"] == "cohere-transcribe", "openai models")
        await stream_checks(session, url, auth, samples, server)
        await breath_checks(session, url, auth, server)
        await notes_checks(session, url, auth)
        await dictionary_checks(session, url, auth)
    await runner.cleanup()


def closing_checks():
    """A quiet "thank you" after a sentence was not said. One said as loudly as the sentence stays."""
    from operator_server.openai_api import drop_unsaid_closing

    def tone(n, amp):
        return (np.sin(np.arange(n) / 16000 * 440 * 2 * np.pi) * amp).astype(np.float32)

    loud, gap = tone(16000, 0.08), np.zeros(8000, dtype=np.float32)
    rng = np.random.default_rng(11)

    def breath(n, rms):  # broadband noise: no pitch, as a breath or a click
        return rng.normal(0, rms, n).astype(np.float32)
    for text in ("Thank you.", "Thanks for watching!", "Dank u wel."):
        check(drop_unsaid_closing(text, gap) == "", f"silent closing is dropped: {text}")
        check(drop_unsaid_closing(text, tone(16000, 0.0001)) == "", f"room noise closing is dropped: {text}")
        check(drop_unsaid_closing(text, tone(1600, 0.08)) == "", f"click closing is dropped: {text}")
        check(drop_unsaid_closing(text, loud) == text, f"spoken closing stays: {text}")
    quiet_end = np.concatenate([loud, gap, breath(8000, 0.004)])
    loud_end = np.concatenate([loud, gap, tone(8000, 0.07)])
    check(drop_unsaid_closing("Look at ending. Thank you.", quiet_end) == "Look at ending.", "a quiet thank you after the sentence is dropped")
    check(drop_unsaid_closing("Look at ending. Thank you.", loud_end) == "Look at ending. Thank you.", "a thank you as loud as the sentence stays")
    check(drop_unsaid_closing("Thank you.", loud) == "Thank you.", "a dictation that is only thank you stays")
    check(drop_unsaid_closing("Thank you.", quiet_end) == "", "a quiet thank you on the tail, after other speech, was not said")
    check(drop_unsaid_closing("Thank you.", loud_end) == "Thank you.", "a loud thank you on the tail was said")
    check(drop_unsaid_closing("Hello there. Dank u wel.", quiet_end) == "Hello there.", "a quiet Dutch closing is dropped")
    check(drop_unsaid_closing("Hello there. Bye.", quiet_end) == "Hello there.", "a quiet bye is dropped")
    check(drop_unsaid_closing("Hello there. Thanks for watching!", quiet_end) == "Hello there.", "a quiet subtitle line is dropped")
    check(drop_unsaid_closing("Hello there. See you next time.", quiet_end) == "Hello there.", "a quiet sign-off is dropped")
    check(drop_unsaid_closing("Hello there. ...opnieuw...", quiet_end) == "Hello there.", "a quiet opnieuw is dropped")
    check(drop_unsaid_closing("Hello there. Please subscribe.", quiet_end) == "Hello there.", "a quiet subscribe line is dropped")
    check(drop_unsaid_closing("Bye.", loud_end) == "Bye.", "a loud bye on the tail was said")
    check(drop_unsaid_closing("Tot ziens. Doe i!", quiet_end) == "Tot ziens. Doe i!", "words that are not the closing stay")
    check(drop_unsaid_closing("I will see you.", quiet_end) == "I will see you.", "a sentence that ends on you stays")
    check(drop_unsaid_closing("Hello there.", quiet_end) == "Hello there.", "a sentence with no closing stays")
    check(drop_unsaid_closing("Thanks for the update.", quiet_end) == "Thanks for the update.", "thanks that opens a sentence stays")
    # (b) still applies, by the maintainer's choice: the filter judges loudness only, as before
    # build 37, so a real "Thanks." said at 1/4 of the sentence's level is dropped like a breath.
    # The text is now the whole-recording pass, where Cohere rarely writes a closing for a breath.
    spoken = np.concatenate([loud, gap, tone(6720, 0.02)])
    breathed = np.concatenate([loud, gap, breath(6720, 0.02 / np.sqrt(2))])
    check(drop_unsaid_closing("We are done. Thanks.", spoken) == "We are done.", "(b) a quiet thanks said aloud is dropped (known)")
    check(drop_unsaid_closing("We are done. Thanks.", breathed) == "We are done.", "a breath as quiet as that thanks is dropped")


def pause_checks():
    """A pause of 0.8 s after speech is one phrase; a short blip, or speech with no pause, is not."""
    from operator_server.openai_api import SpeechGate, Utterances, speech_seconds

    def tone(n):
        return (np.sin(np.arange(n) / 16000 * 440 * 2 * np.pi) * 8000).astype("<i2")

    speech, silence = tone(8000), np.zeros(14400, dtype="<i2")
    utterances = Utterances()
    check(not utterances.add(speech.tobytes()), "speech alone is not a phrase yet")
    check(utterances.add(silence.tobytes()), "0.9 s of quiet after speech is a pause")
    item = utterances.peek()
    audio = None if item is None else item[0]
    consumed = None if item is None else item[1]
    check(audio is not None and len(audio) == 8000 + Utterances.TRAIL and consumed == 22400, f"phrase slice: {None if audio is None else len(audio)} {consumed}")
    check(audio is not None and speech_seconds(audio) > 0.4, "the phrase slice is speech")
    if consumed is not None:
        utterances.commit(consumed)
    check(len(utterances.tail()) == 0 and not utterances.armed, "the pause is consumed")
    check(not utterances.add(np.zeros(16000, dtype="<i2").tobytes()), "more quiet does not repeat the phrase")

    # The dictation chooses the pause. 0.5 s of quiet is enough at 0.4 s, and 0.9 s is not enough at 1.6 s.
    quick = Utterances(pause=0.4)
    check(not quick.add(tone(8000).tobytes()), "speech alone is still not a phrase")
    check(quick.add(np.zeros(8000, dtype="<i2").tobytes()), "0.5 s of quiet is a pause when the wait is 0.4 s")
    slow = Utterances(pause=1.6)
    check(not slow.add(speech.tobytes()) and not slow.add(silence.tobytes()), "0.9 s of quiet waits when the pause is 1.6 s")
    slow.set_pause(0.4)
    check(slow.armed, "shortening the pause sends a phrase that has already been quiet long enough")

    # One short word is its own phrase. It used to wait for 0.4 s of speech, so the word stayed
    # buffered and saying it again sent both copies together.
    word = Utterances()
    check(not word.add(tone(4800).tobytes()), "a word alone is not a phrase yet")
    check(word.add(silence.tobytes()), "a 0.3 s word is sent after the pause")
    first = word.peek()
    check(first is not None and len(first[0]) == 4800 + Utterances.TRAIL, f"the word slice is only that word: {None if first is None else len(first[0])}")
    if first is not None:
        word.commit(first[1])
    check(not word.add(tone(4800).tobytes()), "the repeated word is not a phrase until it pauses")
    check(word.add(silence.tobytes()), "the repeated word is a second phrase")
    second = word.peek()
    check(second is not None and len(second[0]) == 4800 + Utterances.TRAIL, f"the repeat is not both words: {None if second is None else len(second[0])}")

    blip = Utterances()
    blip.add(tone(1600).tobytes())
    check(not blip.add(silence.tobytes()), "a 0.1 s click is not a phrase")
    check(blip.peek() is None, "nothing to send for a click")

    # The floor is the quiet end of the last two seconds, not a fixed level. A night whisper
    # (well under the old 0.02 cut) is still a phrase. Steady room noise is not, and a voice
    # that rises above that noise is.
    def held(seconds, rms):
        value = int(round(rms * 32768))
        return np.full(int(seconds * 16000), value, dtype="<i2")

    whisper = Utterances()
    check(not whisper.add(held(0.4, 0.004).tobytes()), "a whisper alone is not a phrase yet")
    check(whisper.add(silence.tobytes()), "a whisper is sent after the pause")
    heard = whisper.peek()
    check(heard is not None and len(heard[0]) == 6400 + Utterances.TRAIL, f"the whisper slice is only the whisper: {None if heard is None else len(heard[0])}")

    room = Utterances()
    check(not room.add(held(4, 0.05).tobytes()), "steady room noise never becomes a phrase")
    check(room.peek() is None, "nothing to send for room noise")

    above = Utterances()
    above.add(held(2.5, 0.05).tobytes())
    check(not above.add(held(0.4, 0.2).tobytes()), "a voice above the room is not a phrase until it pauses")
    check(above.add(held(1, 0.05).tobytes()), "the voice is sent once the room returns")
    voiced = above.peek()
    check(voiced is not None and speech_seconds(voiced[0], above.speech_threshold) > 0.2, f"the slice still holds the voice: {voiced and speech_seconds(voiced[0], above.speech_threshold)}")

    # A held phrase joins the next one: the next peek starts where it did.
    held_word = Utterances(pause=0.25)
    held_word.add(tone(4800).tobytes())
    check(held_word.add(silence.tobytes()), "a short word pauses")
    first = held_word.peek()
    held_word.hold()
    check(not held_word.add(np.zeros(16000, dtype="<i2").tobytes()) and held_word.peek() is None, "a held phrase waits for new speech")
    held_word.add(tone(8000).tobytes())
    check(held_word.add(silence.tobytes()), "new speech after a held phrase pauses")
    joined = held_word.peek()
    check(first is not None and joined is not None and len(joined[0]) == 4800 + 14400 + 16000 + 8000 + Utterances.TRAIL,
          f"the next phrase starts with the held one: {None if joined is None else len(joined[0])}")
    # The Mac's floor: steady noise over −60 dBFS is not speech; a voice above it is.
    from operator_server.openai_api import has_speech
    hum = np.full(48000, 0.004, dtype=np.float32)
    check(not has_speech(hum), "steady noise at −48 dBFS is not speech")
    check(has_speech(np.concatenate([hum, np.full(8000, 0.05, dtype=np.float32)])), "a voice above the noise is speech")
    check(has_speech(np.full(8000, 0.01, dtype=np.float32)), "a short clip of one word is speech (under 2 s counts the rest as silence)")
    # 1. A real word cropped tightly, as recorded ("three", 486 ms, no silence added): speech.
    from operator_server.openai_api import decode
    three = decode((Path(__file__).parent / "fixtures" / "three-jackson.wav").read_bytes())
    check(0.48 < three.size / 16000 < 0.5 and has_speech(three), f"1. a real 486 ms word is speech: {three.size}")
    # 3. 12 s of steady 150 Hz hum, then 600 ms of silence: not speech.
    hum = np.concatenate([np.sin(np.arange(16000 * 12) / 16000 * 150 * 2 * np.pi) * 0.05, np.zeros(9600)]).astype(np.float32)
    check(not has_speech(hum), "3. 12 s of steady hum and 600 ms of silence is not speech")
    check(not has_speech(np.concatenate([np.zeros(32000, dtype=np.float32), np.full(1600, 0.05, dtype=np.float32)])), "a 0.1 s click is not speech")

    gate = SpeechGate()
    speech, threshold = gate.observe(0.002, 0.02)
    whisper = gate.meter(0.002, 0.02, speech, threshold)
    speech, threshold = gate.observe(0.02, 0.02)
    louder = gate.meter(0.02, 0.02, speech, threshold)
    speech, threshold = gate.observe(0.008, 0.02)
    dip = gate.meter(0.008, 0.02, speech, threshold)
    check(speech and 0.015 < whisper < louder < 0.06 and dip < louder, f"the meter grows with the voice: {whisper} {louder} {dip}")
    check(not gate.observe(0.0004, 0.02)[0], "hiss under −60 dBFS is not speech")
    settled = SpeechGate()
    last = True
    for _ in range(150):
        last = settled.observe(0.05, 0.02)[0]
    check(not last, "steady noise stops counting once the floor catches up")
    check(settled.observe(0.2, 0.02)[0], "a voice above that noise counts")


class BreathModels(StubModels):
    """Cohere as the iPhone saw it: each loud run is a word, and a breath heard on its own (no
    loud run in the clip) becomes `breath` ("Thank you.", "Shalom."). A clip with one loud run
    is `word` ("Yes.")."""

    def __init__(self, breath="Thank you.", word="Yes."):
        super().__init__()
        self.breath, self.word = breath, word

    def transcribe_auto(self, audio, language):
        self.transcribed.append(len(audio))
        usable = audio.size - audio.size % 320
        rms = np.sqrt(np.mean(np.square(audio[:usable].reshape(-1, 320)), axis=1)) if usable else np.zeros(0)
        loud = rms >= 0.05
        runs = int(np.count_nonzero(loud[1:] & ~loud[:-1])) + int(loud[:1].any()) if loud.size else 0
        if runs == 0:
            return (self.breath if np.any(rms >= 0.003) else ""), language or "en"
        if runs == 1:
            return self.word, language or "en"
        return " ".join(f"word{i}" for i in range(runs)) + ".", language or "en"


class ScriptedModels(StubModels):
    """Cohere's text for each call in turn (the last one repeats): the phrase, the tail, the
    whole recording."""

    def __init__(self, *texts):
        super().__init__()
        self.texts = list(texts)

    def transcribe_auto(self, audio, language):
        self.transcribed.append(len(audio))
        index = min(len(self.transcribed), len(self.texts)) - 1
        return self.texts[index], language or "en"


class ByLength(StubModels):
    """Cohere's text by the clip's length: the first (seconds, text) whose seconds it is under."""

    def __init__(self, texts):
        super().__init__()
        self.texts = texts

    def transcribe_auto(self, audio, language):
        self.transcribed.append(len(audio))
        return next((text for seconds, text in self.texts if len(audio) / 16000 < seconds), ""), language or "en"


async def breath_checks(session, url, auth, server):
    """Breaths between and after phrases (iPhone builds 37+, 0.25 s pause): Cohere writes "Thank
    you." or a stray word for a breath heard alone. Such a phrase is never sent alone; a quiet one
    on the tail is dropped; short words said aloud still arrive."""
    ws_url = url.replace("http://", "ws://") + "/v1/stream"
    rng = np.random.default_rng(7)
    tone = (np.sin(np.arange(16000 * 3) / 16000 * 220 * 2 * np.pi) * 8000).astype("<i2")

    def talk(syllables):  # 0.3 s syllables with 0.1 s gaps, about −15 dBFS
        return np.tile(np.concatenate([tone[:4800], np.zeros(1600, dtype="<i2")]), syllables)

    def breath(seconds=0.4):  # broadband, about −40 dBFS
        return (rng.normal(0, 0.01, int(seconds * 16000)) * 32768).astype("<i2")

    def quiet(seconds):
        return np.zeros(int(seconds * 16000), dtype="<i2")

    async def dictate(parts, start, packet=1600):
        """Send each part in packets of `packet` samples (waiting after each part so a pause can
        be sent), stop, and return every message until the result."""
        messages, sent = [], 0
        async with session.ws_connect(ws_url, headers=auth) as ws:
            await ws.receive_json(timeout=2)
            await ws.send_json({"type": "start", "language": "en", **start})
            for part in parts:
                for at in range(0, part.size, packet):  # 100 ms per message, as the app sends them
                    await ws.send_bytes(part[at:at + packet].tobytes())
                sent += part.size
                await asyncio.sleep(0.15)
            await ws.send_json({"type": "stop", "samples": sent})
            while True:
                message = await ws.receive_json(timeout=3)
                messages.append(message)
                if message["type"] in ("result", "error"):
                    return messages

    saved = server.models
    try:
        for said in ("Thank you.", "Shalom."):
            server.models = BreathModels(breath=said)
            # Live (Stream text on), the iPhone's 0.25 s pause: a breath between two sentences
            # joins the next phrase. The tail is transcribed on its own: a breath heard as a
            # closing is dropped (much quieter than the speech before it); another word stays.
            messages = await dictate([talk(6), quiet(0.5), breath(), quiet(0.5), talk(6), quiet(0.5), breath(), quiet(0.6)],
                                     {"pause": 0.25})
            partials = [m["text"] for m in messages if m["type"] == "partial"]
            tail = next((m for m in messages if m["type"] == "tail"), {})
            check(len(partials) == 2 and all(said not in p for p in partials), f"live: a breath is not a phrase ({said}): {partials}")
            check(tail.get("tail") == ("" if said == "Thank you." else said), f"live: the tail heard alone ({said}): {tail}")
            # Stream text off: no phrase and no tail; the result is the whole-recording pass.
            messages = await dictate([talk(12), quiet(1.2), breath(), quiet(0.5), talk(12), quiet(1.2), breath(), quiet(0.6)],
                                     {"pause": 0.25, "live": False})
            check([m["type"] for m in messages] == ["result"] and messages[-1]["text"].count("word") == 24 and said not in messages[-1]["text"],
                  f"live:false: only the whole-recording result ({said}): {messages}")
        # A short word said aloud still arrives: "Yes." in 0.5 s waits for the stop and is the tail,
        # loud or quiet. "Thanks." held for 1.2 s is a phrase of its own.
        server.models = BreathModels(word="Yes.")
        loud_yes = (tone[:8000] * 1.0).astype("<i2")
        quiet_yes = (tone[:8000] * 0.32).astype("<i2")
        for said in (loud_yes, quiet_yes):
            messages = await dictate([talk(6), quiet(0.5), said, quiet(0.6)], {"pause": 0.25})
            tail = next((m for m in messages if m["type"] == "tail"), {})
            check(tail.get("tail") == "Yes." and messages[-1]["text"].startswith("word"), f"a short yes on the tail stays: {messages}")
        # A short word measured as it is transcribed. After a cut 40 samples into a 20 ms frame,
        # the word's frames once measured 0.14 s and the tail itself 0.16 s, so the stop skipped it.
        messages = await dictate([np.concatenate([talk(6), quiet(0.3), quiet(0.0025)]),
                                  np.concatenate([np.zeros(3160, dtype="<i2"), tone[:2200], quiet(0.3)])], {"pause": 0.25},
                                 packet=1 << 20)
        tail = next((m for m in messages if m["type"] == "tail"), {})
        check(tail.get("tail") == "Yes.", f"a short word after an unaligned cut is transcribed: {messages}")
        messages = await dictate([talk(6), quiet(0.5), loud_yes, quiet(0.5), talk(6), quiet(0.6)], {"pause": 0.25})
        partials = [m["text"] for m in messages if m["type"] == "partial"]
        check(len(partials) == 2 and partials[1].count("word") == 7, f"a short yes mid-dictation joins the next phrase: {partials}")
        server.models = BreathModels(word="Thanks.")
        messages = await dictate([talk(6), quiet(0.5), tone[:19200], quiet(0.6), talk(6), quiet(0.6)], {"pause": 0.25})
        partials = [m["text"] for m in messages if m["type"] == "partial"]
        check(partials[1:2] == ["Thanks."], f"a thanks said for 1.2 s is its own phrase: {partials}")
        # (c) is impossible by construction: no text is aligned or joined. Live, the tail is Cohere's
        # text for the tail alone; with Stream text off the text is the whole-recording pass as is.
        breathy = np.concatenate([talk(6), quiet(0.15), breath(), quiet(0.5)])
        for texts in (("Send the file. Thank you.", "Yes.", "Yes.", "Send the file. Yes."),
                      ("Meet at 4:30.", "Yes.", "Yes.", "Meet at 4:30. Yes.")):
            server.models = ScriptedModels(*texts)
            messages = await dictate([breathy, loud_yes, quiet(0.6)], {"pause": 0.25})
            partials = [m["text"] for m in messages if m["type"] == "partial"]
            tail = next((m for m in messages if m["type"] == "tail"), {})
            check(tail.get("tail") == "Yes." and messages[-1]["text"] == texts[3], f"(c) live: the tail heard alone: {partials} {tail}")
            server.models = ScriptedModels(texts[3])
            messages = await dictate([talk(12), quiet(1.2), loud_yes, quiet(0.6)], {"live": False})
            check([m["type"] for m in messages] == ["result"] and messages[-1]["text"] == texts[3], f"(c) live:false: the whole pass: {messages}")
        # (e) is impossible by construction: phrases are not joined. Korean keeps its spaces, Chinese
        # has none: the whole-recording text as Cohere wrote it.
        for said in ("안녕하세요. 반갑습니다.", "今天天气很好。对。"):
            server.models = ScriptedModels(said)
            messages = await dictate([talk(12), quiet(1.2), talk(6), quiet(0.6)], {"live": False})
            check(messages[-1]["text"] == said and messages[-1]["tail"] == said, f"(e) the whole text as written: {messages}")
        # A sentence, then 45 s of steady sound louder than a third of the voice: the whole
        # recording is still transcribed.
        server.models = BreathModels()
        hum = (np.sin(np.arange(16000 * 45) / 16000 * 120 * 2 * np.pi) * 32768 * 0.09).astype("<i2")
        messages = await dictate([talk(12), quiet(1.2), hum], {"live": False})
        result = messages[-1]
        check(result["type"] == "result" and result["text"].startswith("word"), f"a sentence before 45 s of steady sound is transcribed: {result}")
        # (a) is impossible by construction: a result has no "unsaid" marker for an app to clear a
        # note with. A whole text that was only an unsaid closing is empty, as before build 37.
        server.models = ScriptedModels("Hello there.", "Thank you.")
        messages = await dictate([talk(12), quiet(1.2), breath(), quiet(0.6)], {"pause": 0.25})
        result = messages[-1]
        check(result["text"] == "" and "unsaid" not in result, f"(a) no unsaid marker: {result}")
        # Held breaths add up to over 1 s, but are no evidence of speech: no partial. At the stop
        # they are the tail, heard alone.
        server.models = BreathModels(breath="Shalom.")
        messages = await dictate([talk(6), quiet(0.5), breath(), quiet(0.5), breath(), quiet(0.5), breath(), quiet(0.6)], {"pause": 0.25})
        partials = [m["text"] for m in messages if m["type"] == "partial"]
        check(len(partials) == 1, f"held breaths are not a phrase: {partials}")
        # A short recording in a room: a word said reaches Cohere.
        def room(seconds):
            return (rng.normal(0, 0.005, int(seconds * 16000)) * 32768).astype("<i2")
        server.models = BreathModels()
        messages = await dictate([room(0.5), (loud_yes + room(0.5)).astype("<i2"), room(0.5)], {"live": False})
        check(messages[-1]["type"] == "result" and messages[-1]["text"] == "Yes.", f"a short recording of yes: {messages}")
        # 2. A phrase, a held "Yes.", then 45 s of steady hum that raises the recording's floor over
        # the word: the held words are transcribed at the stop whatever the floor, and typed.
        hum45 = (np.sin(np.arange(16000 * 45) / 16000 * 120 * 2 * np.pi) * 32768 * 0.09).astype("<i2")
        server.models = ByLength([(1.0, "Yes."), (5.0, "Move the file."), (47.0, "Yes."), (60.0, "Move the file. Yes.")])
        messages = await dictate([talk(6), quiet(0.5), (tone[:8000] * 0.7).astype("<i2"), quiet(0.6), hum45], {"pause": 0.25})
        partials = [m["text"] for m in messages if m["type"] == "partial"]
        tail = next((m for m in messages if m["type"] == "tail"), {})
        check(partials == ["Move the file."] and tail.get("tail") == "Yes." and messages[-1]["text"] == "Move the file. Yes.",
              f"2. a held word before 45 s of hum is typed at the stop: {partials} {tail} {messages[-1]}")
        # 3. 12 s of steady 150 Hz hum, then 600 ms of silence, never reaches Cohere.
        server.models = BreathModels()
        hum12 = np.concatenate([(np.sin(np.arange(16000 * 12) / 16000 * 150 * 2 * np.pi) * 32768 * 0.05).astype("<i2"), quiet(0.6)])
        for start in ({"live": False}, {"pause": 0.25}):
            server.models.transcribed.clear()
            messages = await dictate([hum12], start)
            check(messages[-1]["type"] == "result" and messages[-1]["text"] == "" and server.models.transcribed == [],
                  f"3. steady hum is not transcribed ({start}): {messages} {server.models.transcribed}")
        # Room noise well over −60 dBFS but steady (the Mac's floor: 3× the quiet tenth) never
        # reaches Cohere, whole or in phrases.
        server.models = BreathModels()
        noise = (rng.normal(0, 0.004, 16000 * 3) * 32768).astype("<i2")
        messages = await dictate([noise], {"pause": 0.25})
        check(messages[-1]["type"] == "result" and messages[-1]["text"] == "" and server.models.transcribed == [],
              f"steady room noise is not transcribed: {messages} {server.models.transcribed}")
    finally:
        server.models = saved


async def stream_checks(session, url, auth, samples, server):
    """`/v1/stream` (openai_api.py): samples while recording, then stop; the result as for a file.
    A pause sends the phrase so far (`partial`); the result is still the whole recording."""
    import aiohttp
    ws_url = url.replace("http://", "ws://") + "/v1/stream"
    try:
        async with session.ws_connect(ws_url):
            check(False, "a stream without a token connected")
    except aiohttp.WSServerHandshakeError as error:
        check(error.status == 401, f"stream without token: {error.status}")
    async with session.ws_connect(ws_url, headers=auth) as ws:
        check((await ws.receive_json(timeout=2))["type"] == "ready", "stream ready")
        pcm = samples.tobytes()
        for start in range(0, len(pcm), 3200):  # 100 ms per message, as the app sends them
            await ws.send_bytes(pcm[start:start + 3200])
        await ws.send_json({"type": "stop", "samples": len(samples)})
        result = await ws.receive_json(timeout=2)
        expected = f"nl:{len(samples)}:{int(round(float((samples.astype(np.float32) / 32768).sum()) * 32768))}"
        check(result["type"] == "result" and result["text"] == expected and result["language"] == "nl"
              and abs(result["duration"] - 1) < 1e-6, f"stream result: {result}")
        check((await ws.receive()).type in (aiohttp.WSMsgType.CLOSE, aiohttp.WSMsgType.CLOSED), "the stream closes after its result")
    async with session.ws_connect(ws_url, headers=auth) as ws:
        await ws.receive_json(timeout=2)
        await ws.send_bytes(samples[:100].tobytes())
        await ws.send_json({"type": "stop", "samples": 200, "language": "en"})
        missing = await ws.receive_json(timeout=2)
        check(missing["type"] == "error" and missing["code"] == "audio-missing", f"stream with missing samples: {missing}")
    async with session.ws_connect(ws_url, headers=auth) as ws:
        await ws.receive_json(timeout=2)
        await ws.send_bytes(samples[:3200].tobytes())
        await ws.send_json({"type": "stop", "samples": 3200, "language": "de"})
        check((await ws.receive_json(timeout=2))["text"].startswith("de:3200:"), "stream with a set language")
    async with session.ws_connect(ws_url, headers=auth) as ws:
        await ws.receive_json(timeout=2)
        await ws.send_json({"type": "cancel"})
        check((await ws.receive()).type in (aiohttp.WSMsgType.CLOSE, aiohttp.WSMsgType.CLOSED), "a cancelled stream closes")
    for pcm in (bytes(64000), (np.sin(np.arange(32000) * 0.1) * 3).astype("<i2").tobytes()):
        async with session.ws_connect(ws_url, headers=auth) as ws:
            await ws.receive_json(timeout=2)
            await ws.send_bytes(pcm)
            await ws.send_json({"type": "stop", "samples": len(pcm) // 2, "language": "en"})
            result = await ws.receive_json(timeout=2)
            check(result["type"] == "result" and result["text"] == "" and result["tail"] == "" and result["partials"] == 0,
                  f"silence/room noise stream stays empty: {result}")
    # A pause streams the phrase; the stop still answers with the whole recording, and `tail` is
    # only the speech after that pause.
    speech = (np.sin(np.arange(8000) / 16000 * 440 * 2 * np.pi) * 8000).astype("<i2")
    quiet = np.zeros(14400, dtype="<i2")
    async with session.ws_connect(ws_url, headers=auth) as ws:
        check((await ws.receive_json(timeout=2))["type"] == "ready", "partial stream ready")
        await ws.send_bytes(speech.tobytes())
        await ws.send_bytes(quiet.tobytes())
        partial = await ws.receive_json(timeout=2)
        length = int(partial["text"].split(":")[1])
        check(partial["type"] == "partial" and partial["seq"] == 1 and partial["language"] == "nl"
              and length == 8000 + 1600 and partial["samples"] == 22400, f"stream partial: {partial}")
        await ws.send_bytes(speech.tobytes())
        server.models.transcribed.clear()
        await ws.send_json({"type": "stop", "samples": 22400 + 8000})
        # The tail goes out first, on its own, before the whole recording is transcribed.
        early = await ws.receive_json(timeout=2)
        tail = int(early["tail"].split(":")[1]) if early.get("tail") else 0
        check(early["type"] == "tail" and early["partials"] == 1 and tail == 8000 and early["language"] == "nl"
              and early["layoutRequested"] is False, f"stream tail message: {early}")
        check(server.models.transcribed[:1] == [8000], f"the tail is transcribed before the whole recording: {server.models.transcribed}")
        result = await ws.receive_json(timeout=2)
        full = int(result["text"].split(":")[1])
        # Old clients read only the result: it keeps every field, with the same tail.
        check(result["type"] == "result" and result["partials"] == 1 and full == 30400 and result["tail"] == early["tail"]
              and {"text", "language", "duration", "seconds", "tail", "partials", "layout", "layoutRequested"} <= result.keys(),
              f"stream result after the tail: {result}")
        check(server.models.transcribed == [8000, 30400], f"stop passes: tail, then whole: {server.models.transcribed}")
        check((await ws.receive()).type in (aiohttp.WSMsgType.CLOSE, aiohttp.WSMsgType.CLOSED), "the stream closes after its result")
    # A client that left during the stop gets no more GPU work: the whole recording is skipped.
    server.models.delay = 0.3
    async with connect(ws_url, additional_headers=auth) as gone:
        check(json.loads(await gone.recv())["type"] == "ready", "leaving stream ready")
        await gone.send(speech.tobytes())
        await gone.send(quiet.tobytes())
        check(json.loads(await asyncio.wait_for(gone.recv(), 3))["type"] == "partial", "leaving stream partial")
        await gone.send(speech.tobytes())
        server.models.transcribed.clear()
        await gone.send(json.dumps({"type": "stop", "samples": 30400}))
        await asyncio.sleep(0.1)  # the tail is being transcribed
        gone.transport.abort()  # the app is killed, or gives up and uploads
    await asyncio.sleep(0.8)
    server.models.delay = 0.0
    check(server.models.transcribed == [8000], f"no whole-recording pass after the app left: {server.models.transcribed}")
    # With no partial there is no tail message: the result comes alone, as before.
    async with session.ws_connect(ws_url, headers=auth) as ws:
        await ws.receive_json(timeout=2)
        await ws.send_bytes(speech.tobytes())
        await ws.send_json({"type": "stop", "samples": 8000})
        only = await ws.receive_json(timeout=2)
        check(only["type"] == "result" and only["partials"] == 0 and only["tail"] == only["text"], f"no partial, no tail message: {only}")
    # The iPhone's fixed language covers the live phrase, final recording, and trailing speech.
    async with session.ws_connect(ws_url, headers=auth) as ws:
        await ws.receive_json(timeout=2)
        await ws.send_json({"type": "start", "pause": 0.4, "language": "de"})
        await ws.send_bytes(speech.tobytes())
        await ws.send_bytes(quiet.tobytes())
        partial = await ws.receive_json(timeout=2)
        check(partial["type"] == "partial" and partial["language"] == "de"
              and partial["text"].startswith("de:"), f"fixed language on the live phrase: {partial}")
        await ws.send_bytes(speech.tobytes())
        await ws.send_json({"type": "stop", "samples": 30400, "language": "de"})
        early = await ws.receive_json(timeout=2)
        check(early["type"] == "tail" and early["language"] == "de" and early["tail"].startswith("de:"), f"fixed language on the early tail: {early}")
        result = await ws.receive_json(timeout=2)
        check(result["language"] == "de" and result["text"].startswith("de:")
              and result["tail"].startswith("de:"), f"fixed language on the final text and tail: {result}")
    # A longer pause, sent with the dictation, holds the phrase. The same audio at 0.4 s sends it.
    async with session.ws_connect(ws_url, headers=auth) as ws:
        check((await ws.receive_json(timeout=2))["type"] == "ready", "configured stream ready")
        await ws.send_json({"type": "start", "pause": 1.6})
        await ws.send_bytes(speech.tobytes())
        await ws.send_bytes(quiet.tobytes())
        await ws.send_json({"type": "stop", "samples": 8000 + 14400})
        held = await ws.receive_json(timeout=2)
        check(held["type"] == "result" and held["partials"] == 0, f"a 1.6 s pause holds the phrase: {held}")
    async with session.ws_connect(ws_url, headers=auth) as ws:
        await ws.receive_json(timeout=2)
        await ws.send_json({"type": "start", "pause": "soon"})
        await ws.send_bytes(speech.tobytes())
        await ws.send_bytes(quiet.tobytes())
        partial = await ws.receive_json(timeout=2)
        check(partial["type"] == "partial" and partial["seq"] == 1, f"a bad pause stays 0.8 s: {partial}")
    async with session.ws_connect(ws_url, headers=auth) as ws:
        await ws.receive_json(timeout=2)
        await ws.send_json({"type": "start", "pause": 0.4})
        await ws.send_bytes(speech.tobytes())
        await ws.send_bytes(np.zeros(8000, dtype="<i2").tobytes())
        early = await ws.receive_json(timeout=2)
        check(early["type"] == "partial" and early["seq"] == 1, f"a 0.4 s pause sends the phrase: {early}")


async def notes_checks(session, url, auth):
    """Notes (notes.py): put, list, sync with since, delete as a tombstone."""
    note = "0b6f7c3e-8d1a-4c2b-9e4f-1a2b3c4d5e6f"
    async with session.get(f"{url}/v1/notes") as r:
        check(r.status == 401, f"notes without token: {r.status}")
    async with session.get(f"{url}/v1/notes", headers=auth) as r:
        start = (await r.json())["now"]
    async with session.put(f"{url}/v1/notes/not-a-uuid", json={"text": "x"}, headers=auth) as r:
        check(r.status == 400, f"note id must be a UUID: {r.status}")
    async with session.put(f"{url}/v1/notes/{note}", json={"text": 3}, headers=auth) as r:
        check(r.status == 400, f"note text must be a string: {r.status}")
    async with session.put(f"{url}/v1/notes/{note}", json={"text": "Buy milk", "created_at": 1000.0, "language": "en", "audio_seconds": 1.5}, headers=auth) as r:
        made = await r.json()
        check(r.status == 200 and made["created_at"] == 1000.0 and made["updated_at"] > start and made["client_id"], f"note put: {made}")
    async with session.put(f"{url}/v1/notes/{note.upper()}", json={"text": "Buy oat milk"}, headers=auth) as r:
        edited = await r.json()
        check(edited["text"] == "Buy oat milk" and edited["created_at"] == 1000.0 and edited["language"] == "en", f"note edit keeps fields: {edited}")
    async with session.get(f"{url}/v1/notes", headers=auth) as r:
        notes = (await r.json())["notes"]
        check([n["id"] for n in notes] == [note], f"notes list: {notes}")
    async with session.delete(f"{url}/v1/notes/{note}", headers=auth) as r:
        check(r.status == 200 and (await r.json())["deleted_at"], f"note delete: {r.status}")
    async with session.delete(f"{url}/v1/notes/0b6f7c3e-0000-4c2b-9e4f-1a2b3c4d5e6f", headers=auth) as r:
        check(r.status == 404, f"delete unknown note: {r.status}")
    async with session.get(f"{url}/v1/notes", headers=auth) as r:
        check((await r.json())["notes"] == [], "a deleted note leaves the list")
    async with session.get(f"{url}/v1/notes", params={"since": str(start)}, headers=auth) as r:
        changed = (await r.json())["notes"]
        check(len(changed) == 1 and changed[0]["deleted_at"] and changed[0]["text"] == "", f"since lists the tombstone: {changed}")


async def dictionary_checks(session, url, auth):
    """Dictionary (dictionary.py): put, list, sync with since, delete as a tombstone."""
    word = "1c7e8d4f-9a2b-4d3c-8e5f-2b3c4d5e6f70"
    async with session.get(f"{url}/v1/dictionary") as r:
        check(r.status == 401, f"dictionary without token: {r.status}")
    async with session.get(f"{url}/v1/dictionary", headers=auth) as r:
        start = (await r.json())["now"]
    async with session.put(f"{url}/v1/dictionary/not-a-uuid", json={"word": "Qwen"}, headers=auth) as r:
        check(r.status == 400, f"word id must be a UUID: {r.status}")
    async with session.put(f"{url}/v1/dictionary/{word}", json={"word": "  "}, headers=auth) as r:
        check(r.status == 400, f"empty word: {r.status}")
    async with session.put(f"{url}/v1/dictionary/{word}", json={"word": "  Qwen  ", "apps": [{"id": "com.apple.MobileSMS", "name": "Messages"}]}, headers=auth) as r:
        made = await r.json()
        check(r.status == 200 and made["word"] == "Qwen" and made["apps"] == [{"id": "com.apple.MobileSMS", "name": "Messages"}], f"word put: {made}")
    other = "1c7e8d4f-9a2b-4d3c-8e5f-2b3c4d5e6f71"
    async with session.put(f"{url}/v1/dictionary/{other}", json={"word": "qwen"}, headers=auth) as r:
        check(r.status == 409, f"duplicate word: {r.status}")
    async with session.get(f"{url}/v1/dictionary", headers=auth) as r:
        words = (await r.json())["words"]
        check([item["word"] for item in words] == ["Qwen"], f"dictionary list: {words}")
    async with session.delete(f"{url}/v1/dictionary/{word}", headers=auth) as r:
        check(r.status == 200 and (await r.json())["deleted_at"], f"word delete: {r.status}")
    async with session.get(f"{url}/v1/dictionary", headers=auth) as r:
        check((await r.json())["words"] == [], "a deleted word leaves the list")
    async with session.get(f"{url}/v1/dictionary", params={"since": str(start)}, headers=auth) as r:
        changed = (await r.json())["words"]
        check(len(changed) == 1 and changed[0]["deleted_at"] and changed[0]["word"] == "", f"since lists the tombstone: {changed}")


async def admin_checks(server, url):
    """The admin API: clients made, used, rotated, revoked and deleted; open connections close."""
    import aiohttp
    from operator_server import admin_api
    runner = await admin_api.start(server, "127.0.0.1", 0)
    admin = f"http://127.0.0.1:{runner.addresses[0][1]}"
    head = {"Authorization": "Bearer " + "a" * 64}
    async with aiohttp.ClientSession() as http:
        async with http.get(f"{admin}/admin/clients") as r:
            check(r.status == 401, f"admin without token: {r.status}")
        async with http.get(f"{admin}/admin/clients", headers={"Authorization": f"Bearer {TOKEN}"}) as r:
            check(r.status == 401, "a client token is not an admin token")
        async with http.post(f"{admin}/admin/clients", json={"name": "Nick's iPhone", "kind": "diction"}, headers=head) as r:
            made = await r.json()
            check(r.status == 201 and len(made["token"]) == 64 and made["client"]["kind"] == "diction", f"create: {made}")
        token, cid = made["token"], made["client"]["id"]
        async with http.post(f"{admin}/admin/clients", json={"name": ""}, headers=head) as r:
            check(r.status == 422, "a client needs a name")
        # The new client connects and its usage counts.
        ws = await connect(url + "/v1", additional_headers={"Authorization": f"Bearer {token}"})
        ready = json.loads(await ws.recv())
        check(ready.get("client") == "Nick's iPhone", f"ready names the client: {ready}")
        await ws.send(frame(1, "u", 0, np.zeros(16000, dtype=np.int16)))
        await ws.send(json.dumps({"id": 1, "type": "ping"}))
        await ws.recv()
        async with http.get(f"{admin}/admin/clients", headers=head) as r:
            rows = {c["id"]: c for c in (await r.json())["clients"]}
            row = rows[cid]
            check(row["live_connections"] == 1 and row["usage"]["connections"] == 1 and abs(row["usage"]["audio_seconds"] - 1) < 0.01, f"usage: {row}")
            check(all("token_sha256" not in c for c in rows.values()), "no hashes in the admin API")
        async with http.patch(f"{admin}/admin/clients/{cid}", json={"name": "iPhone"}, headers=head) as r:
            check((await r.json())["client"]["name"] == "iPhone", "rename")
        # Rotating closes the open connection; the old token stops, the new one works.
        async with http.post(f"{admin}/admin/clients/{cid}/rotate", headers=head) as r:
            new_token = (await r.json())["token"]
        try:
            await asyncio.wait_for(ws.recv(), 2)
            check(False, "rotate closed the connection")
        except Exception:
            pass
        for t, want in ((token, False), (new_token, True)):
            check((server.authenticate(f"Bearer {t}") is not None) == want, f"after rotate, token works: {want}")
        async with http.post(f"{admin}/admin/clients/{cid}/revoke", headers=head) as r:
            check((await r.json())["client"]["revoked_at"] is not None, "revoke")
        check(server.authenticate(f"Bearer {new_token}") is None, "a revoked token stops")
        try:
            async with connect(url + "/v1", additional_headers={"Authorization": f"Bearer {new_token}"}):
                check(False, "a revoked client connects")
        except InvalidStatus as error:
            check(error.response.status_code == 401, "revoked: 401")
        async with http.delete(f"{admin}/admin/clients/{cid}", headers=head) as r:
            check(r.status == 204, "delete")
        async with http.get(f"{admin}/admin/status", headers=head) as r:
            body = await r.json()
            check(r.status == 200 and body["server"] == "stub" and body["clients"] == 1, f"status: {body}")
            check(body["today"]["audio_seconds"] > 0 and body["today"]["requests"] >= 1, f"today's usage: {body['today']}")
            calls = {row["kind"]: row for row in body["performance"]["calls"]}
            check(body["performance"]["window_seconds"] == 900 and "transcribe" in calls, f"performance: {body['performance']}")
            check(calls["transcribe"]["calls"] >= 1 and calls["transcribe"]["run_ms"]["p95"] >= calls["transcribe"]["run_ms"]["p50"] >= 0, f"transcribe stats: {calls['transcribe']}")

        # Model precision: Auto picks 16-bit on 20 GB cards and up; a change that alters what loads restarts.
        from operator_server import settings
        check(settings.resolve("auto", 24_000_000_000)[0] == "bf16" and settings.resolve("auto", 16_000_000_000)[0] == "int8"
              and settings.resolve("bf16", 16_000_000_000)[0] == "bf16", "auto precision by card size")
        exits = []
        server.exit = exits.append
        server.models.weights = {"mode": "auto", "active": "bf16", "reason": "auto: 24 GB card", "fixed": False, "card_gb": 24.0}
        async with http.get(f"{admin}/admin/status", headers=head) as r:
            check((await r.json())["weights"]["active"] == "bf16", "status shows the precision")
        async with http.put(f"{admin}/admin/settings", json={"weights": "fp4"}, headers=head) as r:
            check(r.status == 422, f"unknown precision: {r.status}")
        async with http.put(f"{admin}/admin/settings", json={"weights": "auto"}, headers=head) as r:
            body = await r.json()
            check(r.status == 200 and body["restart"] is False, f"same precision, no restart: {body}")
        async with http.put(f"{admin}/admin/settings", json={"weights": "int8"}, headers=head) as r:
            body = await r.json()
            check(body["restart"] is True and settings.load(server.clients.data)["weights"] == "int8", f"8-bit saved, restart: {body}")
        await asyncio.sleep(0.7)
        check(exits and "int8" in exits[0], f"the engine restarts: {exits}")
        server.models.weights["fixed"] = True
        async with http.put(f"{admin}/admin/settings", json={"weights": "bf16"}, headers=head) as r:
            check(r.status == 409, f"OPERATOR_SERVER_WEIGHTS wins: {r.status}")
    await runner.cleanup()


asyncio.run(main())
