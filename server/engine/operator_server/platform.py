"""The web platform (server/web, docs/platform.md): who a device token belongs to, and the usage
the engine measured per device. The engine calls it with its admin token (`/internal/...`).

Device tokens start with `drd_` (a device signed in through the platform); other tokens are the
engine's own clients (clients.py). Answers are cached briefly: known devices for CACHE_SECONDS,
unknown tokens for MISS_SECONDS; a signed-out device is dropped at once (`forget`, called through
the admin API). Usage is added up here and sent every FLUSH_SECONDS.
"""
from __future__ import annotations

import asyncio
import hashlib
import json
import sqlite3
import uuid
from typing import TYPE_CHECKING
from datetime import datetime, timezone
from pathlib import Path
import time
from dataclasses import dataclass

import aiohttp

from .common import log

if TYPE_CHECKING:
    from .notes import NoteStore

DEVICE_PREFIX = "drd_"
CACHE_SECONDS = 60.0
MISS_SECONDS = 10.0
FLUSH_SECONDS = 10.0


@dataclass
class DeviceClient:
    """A signed-in device, standing in for a Client on its connections."""

    device_id: int
    name: str
    user_id: int
    user: str
    team: str

    @property
    def id(self) -> str:
        return f"device-{self.device_id}"

    @property
    def user_key(self) -> str:
        return f"user-{self.user_id}"


class Platform:
    def __init__(self, url: str, admin_token: str, data: Path | None = None):
        self.url = url.rstrip("/")
        self.admin_token = admin_token
        self.cache: dict[str, tuple[float, DeviceClient | None]] = {}
        self.pending: dict[int, list[float]] = {}  # device id -> [dictations, audio seconds]
        self.session: aiohttp.ClientSession | None = None
        self.failing_since: float | None = None
        self.saved_notes: NoteStore | None = None
        self.transcripts = sqlite3.connect(data / "transcript-outbox.sqlite3" if data else ":memory:")
        self.transcripts.execute("create table if not exists outbox (device_id integer, source_id text, body text not null, primary key (device_id, source_id))")
        self.transcripts.commit()
        if data is not None:
            (data / "transcript-outbox.sqlite3").chmod(0o600)

    def http(self) -> aiohttp.ClientSession:
        if self.session is None or self.session.closed:
            self.session = aiohttp.ClientSession(
                timeout=aiohttp.ClientTimeout(total=3),
                headers={"Authorization": f"Bearer {self.admin_token}", "Accept": "application/json"})
        return self.session

    async def device(self, token: str) -> DeviceClient | None:
        """The device this token belongs to, or None (unknown, signed out, or the platform is down)."""
        key = hashlib.sha256(token.encode()).hexdigest()
        cached = self.cache.get(key)
        if cached is not None and cached[0] > time.monotonic():
            return cached[1]
        try:
            async with self.http().post(f"{self.url}/internal/devices/authenticate", json={"token": token}) as response:
                if response.status == 404:
                    self.cache[key] = (time.monotonic() + MISS_SECONDS, None)
                    return None
                response.raise_for_status()
                data = await response.json()
        except (aiohttp.ClientError, asyncio.TimeoutError) as error:
            log(f"platform: cannot check a device token: {error}")
            return None
        device = DeviceClient(int(data["device_id"]), str(data["name"]), int(data["user_id"]), str(data["user"]), str(data["team"]))
        self.cache[key] = (time.monotonic() + CACHE_SECONDS, device)
        return device

    def forget(self, device_id: int) -> None:
        """A device signed out: its token stops working here at once."""
        for key, (_, device) in list(self.cache.items()):
            if device is not None and device.device_id == device_id:
                del self.cache[key]

    def add_usage(self, device_id: int, dictations: int = 0, audio_seconds: float = 0.0) -> None:
        entry = self.pending.setdefault(device_id, [0, 0.0])
        entry[0] += dictations
        entry[1] += audio_seconds

    def add_transcript(self, device_id: int, text: str, *, source_id: str | None = None,
                       created_at: float | None = None, language: str | None = None,
                       audio_seconds: float | None = None, transcription_seconds: float | None = None) -> bool:
        """Durable delivery, idempotent on the platform. Never delay dictation for the web UI."""
        if not text.strip():
            return True
        body = {"device_id": device_id, "source_id": source_id or str(uuid.uuid4()), "text": text,
                "created_at": datetime.fromtimestamp(created_at or time.time(), timezone.utc).isoformat(),
                "language": language, "audio_seconds": audio_seconds, "transcription_seconds": transcription_seconds}
        try:
            self.transcripts.execute("insert or replace into outbox values (?, ?, ?)",
                                    (device_id, body["source_id"], json.dumps(body)))
            self.transcripts.commit()
            return True
        except sqlite3.Error:
            self.transcripts.rollback()
            log("platform: cannot queue transcript history; dictation still succeeds")
            return False

    async def flush_transcripts(self) -> None:
        if self.saved_notes is not None:
            try:
                self.saved_notes.queue_history(self)
            except sqlite3.Error:
                log("platform: saved note history deferred")
        rows = self.transcripts.execute("select device_id, source_id, body from outbox limit 100").fetchall()
        for device_id, source_id, body in rows:
            try:
                async with self.http().post(f"{self.url}/internal/transcripts", json=json.loads(body)) as response:
                    # Deleted users/devices cannot receive history. Do not retain their text.
                    if response.status in (400, 404, 410, 413, 422):
                        log(f"platform: discarded invalid transcript (HTTP {response.status})")
                    else:
                        # Authentication, throttling and server failures may recover.
                        response.raise_for_status()
            except (aiohttp.ClientError, asyncio.TimeoutError):
                log("platform: transcript delivery deferred")
                return
            self.transcripts.execute("delete from outbox where device_id = ? and source_id = ? and body = ?",
                                    (device_id, source_id, body))
            self.transcripts.commit()

    async def flush(self) -> None:
        await self.flush_transcripts()
        if not self.pending:
            return
        sending, self.pending = self.pending, {}
        items = [{"device_id": i, "dictations": int(d), "audio_seconds": round(a, 3)} for i, (d, a) in sending.items()]
        try:
            async with self.http().post(f"{self.url}/internal/devices/usage", json={"items": items}) as response:
                response.raise_for_status()
            self.failing_since = None
        except (aiohttp.ClientError, asyncio.TimeoutError) as error:
            for i, (d, a) in sending.items():  # keep it for the next try
                self.add_usage(i, int(d), a)
            if self.failing_since is None:
                self.failing_since = time.monotonic()
                log(f"platform: cannot send usage yet: {error}")

    async def flush_forever(self) -> None:
        while True:
            await asyncio.sleep(FLUSH_SECONDS)
            await self.flush()
