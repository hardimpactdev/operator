"""The WebSocket service (protocol: server/README.md).

One connection per Operator worker. Binary messages are audio frames in operator-native's fd 3 format;
text messages are JSON requests with an `id`, answered with `result` or `error` and the same id.
Audio sessions belong to their connection. Model calls run one at a time on one thread, so the
event loop keeps receiving audio (and answering pings) while the GPU works. A `cancel` message
(`{"type": "cancel", "call": <id>}`, no reply) drops a request its caller gave up on; a request
whose caller cancelled or disconnected is skipped before it reaches the GPU.

A watchdog ends the process when the GPU is gone (a call stuck for GPU_STUCK seconds, or a CUDA
error, after which every call fails); Docker's restart policy then starts it again. An idle GPU is
probed every GPU_PROBE seconds, so a broken one is found before the next dictation. `/health`
answers 503 with the reason.
"""
from __future__ import annotations

import asyncio
import json
import os
import struct
import time
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from http import HTTPStatus
from typing import TYPE_CHECKING

import numpy as np
from websockets.asyncio.server import ServerConnection, serve
from websockets.exceptions import ConnectionClosed
from websockets.http11 import Request, Response

from .clients import Client, ClientStore
from .common import Cancelled, MAX_STREAM_SECONDS, RATE, log, pcm_audio
from .platform import DEVICE_PREFIX, DeviceClient, Platform

if TYPE_CHECKING:
    from .models import Models

PROTOCOL = 1
VERSION = "0.1.0"
GPU_STUCK = 60.0  # seconds; the longest real call (a long recording) takes a few seconds
GPU_PROBE = 30.0
WATCH_EVERY = 5.0
STATS_WINDOW = 900.0  # seconds of model calls the admin API summarises


class CallStats:
    """Recent model calls: how long each waited for the GPU thread and how long it ran."""

    def __init__(self):
        self.calls: deque[tuple[float, str, float, float, bool]] = deque(maxlen=20_000)

    def add(self, kind: str, wait: float, run: float, ok: bool) -> None:
        self.calls.append((time.monotonic(), kind, wait, run, ok))

    def summary(self, window: float = STATS_WINDOW) -> list[dict]:
        since = time.monotonic() - window
        kinds: dict[str, list[tuple[float, float, bool]]] = {}
        for at, kind, wait, run, ok in list(self.calls):
            if at >= since:
                kinds.setdefault(kind, []).append((wait, run, ok))

        def spread(values: list[float]) -> dict | None:
            if not values:
                return None
            values = sorted(values)
            pick = lambda p: round(values[round(p * (len(values) - 1))] * 1000, 1)
            return {"p50": pick(0.5), "p95": pick(0.95)}

        return [{"kind": kind, "calls": len(rows), "errors": sum(1 for r in rows if not r[2]),
                 "wait_ms": spread([r[0] for r in rows]), "run_ms": spread([r[1] for r in rows if r[2]])}
                for kind, rows in sorted(kinds.items(), key=lambda kv: -len(kv[1]))]


def fatal_gpu_error(error: BaseException) -> bool:
    """A CUDA error poisons the process (every later call fails); running out of memory does not."""
    text = f"{type(error).__name__}: {error}"
    if "OutOfMemoryError" in text or "out of memory" in text:
        return False
    return any(sign in text for sign in ("AcceleratorError", "CUDA error", "CUBLAS_STATUS", "cuDNN error"))
MAX_SESSION_SAMPLES = MAX_STREAM_SECONDS * RATE
SESSION_LIMIT = 8
AUDIO_WAIT = 5.0
DICTATION_IDLE = 15.0  # seconds without audio or requests: a dictation gives up its user's turn


def user_key(client: Client | DeviceClient) -> str:
    """Whose turn a dictation takes: a signed-in user (all their devices), else the client itself."""
    return client.user_key if isinstance(client, DeviceClient) else client.id


class Dictations:
    """One dictation at a time per user (docs/platform.md). A dictation is an audio session: it holds
    its user's turn from its first model call until it is dropped (frame kind 2, which Operator sends
    after its final transcription), its connection closes, or it is idle for DICTATION_IDLE seconds.
    Another dictation of that user waits for the turn; its audio keeps arriving meanwhile."""

    def __init__(self) -> None:
        self.holders: dict[str, list] = {}  # user -> [connection, session id, last activity]
        self.changed = asyncio.Event()

    def free_for(self, user: str, connection: "Connection", sid: str) -> bool:
        holder = self.holders.get(user)
        return (holder is None or (holder[0] is connection and holder[1] == sid) or holder[0].closed
                or time.monotonic() - holder[2] > DICTATION_IDLE)

    async def enter(self, user: str, connection: "Connection", sid: str) -> None:
        while True:
            changed = self.changed
            if self.free_for(user, connection, sid):
                break
            try:
                await asyncio.wait_for(changed.wait(), timeout=1.0)
            except TimeoutError:
                pass
        self.holders[user] = [connection, sid, time.monotonic()]

    def touch(self, user: str, connection: "Connection", sid: str) -> None:
        holder = self.holders.get(user)
        if holder is not None and holder[0] is connection and holder[1] == sid:
            holder[2] = time.monotonic()

    def leave(self, user: str, connection: "Connection", sid: str | None = None) -> None:
        holder = self.holders.get(user)
        if holder is not None and holder[0] is connection and (sid is None or holder[1] == sid):
            del self.holders[user]
            changed, self.changed = self.changed, asyncio.Event()
            changed.set()


class Session:
    def __init__(self) -> None:
        self.samples = bytearray()  # little-endian int16
        self.grew = asyncio.Event()
        self.too_long = False

    @property
    def count(self) -> int:
        return len(self.samples) // 2


class Connection:
    def __init__(self, server: "OperatorServer", socket: ServerConnection, client: Client | DeviceClient):
        self.server = server
        self.socket = socket
        self.client = client
        self.user = user_key(client)
        self.closed = False
        self.address = socket.remote_address[0] if socket.remote_address else None
        self.sessions: dict[str, Session] = {}
        # Requests still being answered, by id: `cancel` and a disconnect cancel them.
        self.tasks: dict = {}
        self.untracked: set[asyncio.Task] = set()
        self.cancelled: set = set()

    def alive(self, rid) -> bool:
        """Whether the caller of request `rid` still waits for it (checked on the GPU thread too)."""
        return not self.closed and (rid is None or rid not in self.cancelled)

    def cancel(self, rid) -> None:
        """The caller gave up on `rid` (it ran on its own device): drop the request, waiting or queued."""
        task = self.tasks.get(rid)
        if task is None:
            return
        self.cancelled.add(rid)
        task.cancel()

    def cancel_all(self) -> None:
        for task in [*self.tasks.values(), *self.untracked]:
            task.cancel()

    def receive_frame(self, data: bytes) -> None:
        """u8 kind (1 samples, 2 drop), u8 id length, id, u32 offset, u32 count, count × i16."""
        if len(data) < 2:
            return
        kind, length = data[0], data[1]
        head = 2 + length + 8
        if len(data) < head:
            return
        sid = data[2 : 2 + length].decode("utf-8", "replace")
        offset, count = struct.unpack_from("<II", data, 2 + length)
        if kind == 2:
            self.sessions.pop(sid, None)
            self.server.dictations.leave(self.user, self, sid)
            return
        if kind != 1 or len(data) < head + 2 * count:
            return
        session = self.sessions.get(sid)
        if session is None:
            # A session starts at offset 0 (as SessionAudio.swift).
            if offset != 0:
                return
            session = self.sessions[sid] = Session()
            while len(self.sessions) > SESSION_LIMIT:
                oldest = next(iter(self.sessions))
                del self.sessions[oldest]
                self.server.dictations.leave(self.user, self, oldest)
        have = session.count
        if session.too_long or offset > have:
            return
        if offset + count > MAX_SESSION_SAMPLES:
            session.too_long = True
            session.samples.clear()
            session.grew.set()
            self.server.dictations.leave(self.user, self, sid)
            return
        skip = have - offset
        if skip < count:
            session.samples += data[head + 2 * skip : head + 2 * count]
            session.grew.set()
            self.server.dictations.touch(self.user, self, sid)
            self.server.seen(self.client, self.address, audio_seconds=(count - skip) / 16000)

    async def audio(self, ref: dict) -> np.ndarray:
        sid, start, end = str(ref["session"]), int(ref["start"]), int(ref["end"])
        deadline = time.monotonic() + AUDIO_WAIT
        while True:
            session = self.sessions.get(sid)
            if end > MAX_SESSION_SAMPLES or (session is not None and session.too_long):
                raise RequestError("too-long", f"a recording may last {MAX_STREAM_SECONDS // 60} minutes")
            if session is not None and session.count >= end:
                return pcm_audio(session.samples, start, end)
            left = deadline - time.monotonic()
            if left <= 0:
                have = session.count if session else None
                raise RequestError("audio-missing", f"session {sid} has {have} samples, the request needs {end}")
            if session is None:
                await asyncio.sleep(min(0.05, left))
                continue
            session.grew.clear()
            try:
                await asyncio.wait_for(session.grew.wait(), timeout=left)
            except TimeoutError:
                pass

    async def take_turn(self, ref: dict) -> None:
        """Waits while another dictation of this user runs (Dictations)."""
        sid = str(ref["session"])
        await self.server.dictations.enter(self.user, self, sid)
        self.server.dictations.touch(self.user, self, sid)

    async def handle(self, request: dict) -> dict:
        kind = request.get("type")
        models = self.server.models
        rid = request.get("id")
        alive = lambda: self.alive(rid)  # noqa: E731
        if kind == "ping":
            return {}
        if kind == "transcribe":
            audio = await self.audio(request["audio"])
            await self.take_turn(request["audio"])
            lang = request.get("language")
            # Automatic ("auto" or none): `language` is the code Cohere wrote for the audio. Named
            # `transcribe` for the admin API's performance rows (the upload is `transcribe_auto`).
            def transcribe(audio, language):
                return models.transcribe_auto(audio, language)
            (text, language), seconds = await self.server.run(transcribe, audio, str(lang) if lang else None, alive=alive)
            return {"text": text, "language": language, "seconds": seconds}
        if kind == "detect":
            # Mac builds from before Transcribe 2 ask for language probabilities ("frames" is ignored).
            audio = await self.audio(request["audio"])
            await self.take_turn(request["audio"])
            probabilities, seconds = await self.server.run(models.detect, audio, alive=alive)
            return {"probabilities": probabilities, "seconds": seconds}
        if kind in ("prefix", "decide", "rewrite"):
            try:
                decider = models.decider(request.get("model"))
            except KeyError:
                raise RequestError("unknown-model", f"no decision model {request.get('model')!r} on this server")
        if kind == "prefix":
            tokens = request.get("tokens") or {}
            mismatched = [name for name, value in tokens.items() if decider.tokens().get(name) != value]
            if mismatched:
                raise RequestError("tokenizer", f"the client's cleanup tokenizer differs ({', '.join(mismatched)})")
            digest, seconds = await self.server.run(decider.add_prefix, request["ids"], alive=alive)
            return {"prefix": digest, "seconds": seconds}
        if kind == "decide":
            digest = str(request["prefix"])
            if digest not in decider.prefixes:
                raise RequestError("unknown-prefix", "send the prefix first")
            try:
                (choices, probabilities), seconds = await self.server.run(
                    decider.decide, digest, request["input"], request["items"], float(request.get("threshold", 0.3)),
                    alive=alive)
            except KeyError:  # dropped by a newer prefix while this request waited
                raise RequestError("unknown-prefix", "send the prefix first")
            return {"choices": choices, "probabilities": probabilities, "seconds": seconds, "model": decider.pin.key}
        if kind == "rewrite":
            digest = str(request["prefix"])
            if digest not in decider.prefixes:
                raise RequestError("unknown-prefix", "send the prefix first")
            limit = max(1, min(int(request.get("limit", 256)), 512))
            drafts = request.get("drafts")
            try:
                tokens, seconds = await self.server.run(
                    decider.rewrite, digest, request["input"], limit, request.get("stop", []), drafts, alive=alive)
            except KeyError:  # dropped by a newer prefix while this request waited
                raise RequestError("unknown-prefix", "send the prefix first")
            return {"tokens": tokens, "seconds": seconds, "model": decider.pin.key}
        raise RequestError("unknown-request", f"unknown request {kind!r}")

    async def answer(self, request: dict) -> None:
        rid = request.get("id")
        if request.get("type") != "ping":
            self.server.seen(self.client, self.address, request=True, dictation=request.get("type") == "transcribe")
        try:
            body = await self.handle(request)
            reply = {"type": "result", "id": rid, **body}
        except Skipped:
            return  # its caller left: nobody waits for an answer
        except RequestError as error:
            log(f"{request.get('type')}: {error.code}: {error}")
            reply = {"type": "error", "id": rid, "code": error.code, "message": str(error)}
        except (ValueError, TypeError) as error:
            reply = {"type": "error", "id": rid, "code": "bad-request", "message": str(error)}
        except Exception as error:  # a model failure answers this request; the connection stays
            log(f"{request.get('type')}: {type(error).__name__}: {error}")
            reply = {"type": "error", "id": rid, "code": "failed", "message": f"{type(error).__name__}: {error}"}
        try:
            await self.socket.send(json.dumps(reply))
        except Exception:
            pass

    async def serve(self) -> None:
        await self.socket.send(json.dumps({
            "type": "ready", "protocol": PROTOCOL, "version": VERSION, "server": self.server.name, "client": self.client.name,
            **({"user": self.client.user, "team": self.client.team} if isinstance(self.client, DeviceClient) else {}),
            "models": {"speech": "cohere-transcribe", "detector": "cohere-transcribe", "decisions": list(self.server.models.deciders)},
        }))
        async for message in self.socket:
            if isinstance(message, bytes):
                self.receive_frame(message)
                continue
            try:
                request = json.loads(message)
            except json.JSONDecodeError:
                continue
            if not isinstance(request, dict):
                continue
            # The caller timed out and ran the call on its own device: no answer, no GPU time.
            if request.get("type") == "cancel":
                self.cancel(request.get("call"))
                continue
            # Requests wait for their audio concurrently; the model thread keeps them in order.
            task = asyncio.create_task(self.answer(request))
            rid = request.get("id")
            if isinstance(rid, (int, str)) and rid not in self.tasks:
                self.tasks[rid] = task

                def done(_, rid=rid, task=task):
                    if self.tasks.get(rid) is task:
                        del self.tasks[rid]
                    self.cancelled.discard(rid)
                task.add_done_callback(done)
            else:
                self.untracked.add(task)
                task.add_done_callback(self.untracked.discard)


class RequestError(Exception):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code


class Skipped(Exception):
    """A queued model call whose caller left before the GPU thread reached it."""


class OperatorServer:
    def __init__(self, models: Models, clients: ClientStore, name: str, admin_token: str = "",
                 platform: Platform | None = None):
        self.models = models
        self.clients = clients
        self.platform = platform
        self.dictations = Dictations()
        self.name = name
        self.admin_token = admin_token
        self.started_at = time.time()
        self.executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="gpu")
        # The watchdog's view of the GPU thread (monotonic times).
        self.gpu_call_started: float | None = None
        self.gpu_ok_at = time.monotonic()
        self.gpu_fatal: str | None = None
        self.stats = CallStats()
        self.skipped = 0  # model calls dropped before the GPU because their caller left
        # Open WebSocket connections per client id (revoking closes them).
        self.live: dict[str, set[Connection]] = {}

    async def run(self, fn, *args, record: bool = True, alive=None):
        """`fn(*args)` on the GPU thread, one call at a time. `alive`: checked when the call's turn
        comes; a call whose caller left (cancelled or disconnected) is skipped, so a retry does not
        queue behind orphaned work. A call already running finishes; its answer is dropped."""
        queued = time.monotonic()
        kind = getattr(fn, "__name__", "call")

        def timed():
            if alive is not None and not alive():
                self.skipped += 1
                raise Skipped(kind)
            began = self.gpu_call_started = time.monotonic()
            started = time.perf_counter()
            ok = False
            dropped = False
            try:
                result = fn(*args)
                self.models.sync()
                ok = True
            except Cancelled:
                # Work for a pause that its stream no longer needs: not a failed call.
                dropped = True
                self.models.sync()
                raise
            except Exception as error:
                if fatal_gpu_error(error):
                    self.gpu_fatal = f"{type(error).__name__}: {error}"
                raise
            finally:
                self.gpu_call_started = None
                took = time.perf_counter() - started
                if record and not dropped:
                    self.stats.add(kind, began - queued, took, ok)
            self.gpu_ok_at = time.monotonic()
            return result, took
        return await asyncio.get_running_loop().run_in_executor(self.executor, timed)

    # MARK: Watchdog

    def health(self) -> str | None:
        """Why the GPU is not usable, or None."""
        if self.gpu_fatal:
            return f"GPU failed: {self.gpu_fatal}"
        started = self.gpu_call_started
        if started is not None and time.monotonic() - started > GPU_STUCK:
            return f"a model call has run for {time.monotonic() - started:.0f} s"
        return None

    def exit(self, reason: str) -> None:
        log(f"exiting: {reason}")
        os._exit(70)

    async def probe(self) -> None:
        try:
            await self.run(getattr(self.models, "probe", lambda: None), record=False)
        except Exception as error:
            log(f"GPU probe failed: {error}")

    async def watch_gpu(self) -> None:
        probing: asyncio.Task | None = None
        while True:
            await asyncio.sleep(WATCH_EVERY)
            if reason := self.health():
                self.exit(reason)
                return
            idle = self.gpu_call_started is None and time.monotonic() - self.gpu_ok_at > GPU_PROBE
            if idle and (probing is None or probing.done()):
                probing = asyncio.create_task(self.probe())

    @staticmethod
    def bearer(header: str) -> str:
        return header[7:].strip() if header.startswith("Bearer ") else ""

    def authenticate(self, header: str) -> Client | None:
        """The engine's own client whose token is in an Authorization header, unless revoked."""
        return self.clients.authenticate(self.bearer(header))

    async def identify(self, header: str) -> Client | DeviceClient | None:
        """A signed-in device (token `drd_…`, checked with the platform) or one of the engine's clients."""
        token = self.bearer(header)
        if token.startswith(DEVICE_PREFIX):
            return await self.platform.device(token) if self.platform is not None else None
        return self.clients.authenticate(token)

    def seen(self, client: Client | DeviceClient, address: str | None, *, connection: bool = False,
             request: bool = False, audio_seconds: float = 0.0, dictation: bool = False) -> None:
        """Usage: server daily totals plus per-device or per-client counters."""
        if isinstance(client, DeviceClient):
            self.clients.record_usage(request=request, audio_seconds=audio_seconds)
            if self.platform is not None and (dictation or audio_seconds):
                self.platform.add_usage(client.device_id, int(dictation), audio_seconds)
            return
        self.clients.seen(client, address, connection=connection, request=request, audio_seconds=audio_seconds)

    async def process_request(self, connection: ServerConnection, request: Request) -> Response | None:
        if request.path == "/health":
            if reason := self.health():
                return connection.respond(HTTPStatus.SERVICE_UNAVAILABLE, reason + "\n")
            return connection.respond(HTTPStatus.OK, "ok\n")
        if request.path != "/v1":
            return connection.respond(HTTPStatus.NOT_FOUND, "Not found\n")
        client = await self.identify(request.headers.get("Authorization", ""))
        if client is None:
            return connection.respond(HTTPStatus.UNAUTHORIZED, "Wrong, revoked or missing token\n")
        connection.operator_client = client
        return None

    async def handler(self, socket: ServerConnection) -> None:
        peer = socket.remote_address[0] if socket.remote_address else "?"
        client: Client | DeviceClient = socket.operator_client
        connection = Connection(self, socket, client)
        self.live.setdefault(client.id, set()).add(connection)
        self.seen(client, connection.address, connection=True)
        log(f"{peer} connected ({client.name})")
        try:
            await connection.serve()
        except ConnectionClosed:
            pass  # a client that quits without a close frame (a killed worker, a lost network)
        finally:
            # Queued model calls of this connection are skipped; waiting requests end now.
            connection.closed = True
            connection.cancel_all()
            self.dictations.leave(connection.user, connection)
            self.live.get(client.id, set()).discard(connection)
            log(f"{peer} disconnected ({client.name})")

    def live_count(self, client_id: str) -> int:
        return len(self.live.get(client_id, ()))

    async def disconnect(self, client_id: str) -> None:
        """Closes a client's open connections (after revoking or deleting it)."""
        for connection in list(self.live.get(client_id, ())):
            try:
                await connection.socket.close(4001, "client revoked")
            except Exception:
                pass

    async def flush_usage(self) -> None:
        while True:
            await asyncio.sleep(5)
            try:
                self.clients.flush_if_due()
            except Exception as e:
                log(f"clients: could not save usage: {e}")

    async def listen(self, host: str, port: int, openai_port: int | None = None,
                     admin_host: str = "127.0.0.1", admin_port: int | None = None) -> None:
        asyncio.create_task(self.flush_usage())
        asyncio.create_task(self.watch_gpu())
        if self.platform is not None:
            asyncio.create_task(self.platform.flush_forever())
        if openai_port:
            from . import openai_api
            await openai_api.start(self, host, openai_port)
        if admin_port:
            from . import admin_api
            await admin_api.start(self, admin_host, admin_port)
        async with serve(self.handler, host, port, process_request=self.process_request, max_size=16 << 20,
                         compression=None, ping_interval=20, ping_timeout=20) as server:
            log(f"listening on {host}:{port} as {self.name}")
            await server.serve_forever()
