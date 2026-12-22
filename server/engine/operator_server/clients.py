"""The server's clients: who may use it, with one token each (server/README.md "Clients").

`<data>/clients.json` (0600) holds every client: an id, a name, a kind (`operator`, `diction`,
`gateway` or `other`), the SHA-256 of its token (the token itself is shown once, when it is made),
the first characters of the token for recognition, when it was made, last seen and revoked, and
usage counters. The first start after the switch to clients turns the old single token
(`<data>/token`) into the first client, so nothing that already connects needs a new token.
`OPERATOR_SERVER_TOKEN`, when set, is a client too ("environment"), shown but not revocable.

The store lives in the event loop's thread; writes are atomic (temp file and rename) and at most
every few seconds for usage alone.
"""
from __future__ import annotations

import hashlib
import hmac
import json
import secrets
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path

from .environment import env
from .common import log

KINDS = ("operator", "diction", "gateway", "other")
USAGE_FLUSH = 10.0
DAYS_KEPT = 60


def digest(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def now() -> float:
    return round(time.time(), 3)


def today() -> str:
    return time.strftime("%Y-%m-%d")


@dataclass
class Usage:
    connections: int = 0
    requests: int = 0
    audio_seconds: float = 0.0
    last_address: str | None = None
    # Per day (local date, the last DAYS_KEPT days): {"requests": n, "audio_seconds": s}.
    days: dict = field(default_factory=dict)


@dataclass
class Client:
    id: str
    name: str
    kind: str
    token_sha256: str
    token_hint: str
    created_at: float
    last_seen_at: float | None = None
    revoked_at: float | None = None
    environment: bool = False
    usage: Usage = field(default_factory=Usage)

    def public(self, live: int = 0) -> dict:
        """What the admin API shows: no hash."""
        data = asdict(self)
        data.pop("token_sha256")
        data["live_connections"] = live
        return data


class ClientStore:
    def __init__(self, data: Path):
        self.path = data / "clients.json"
        self.data = data
        self.clients: dict[str, Client] = {}
        # Server totals include signed-in devices and survive client deletion.
        self.days: dict = {}
        self.dirty_at: float | None = None
        self.load()

    # MARK: Persistence

    def load(self) -> None:
        if self.path.exists():
            stored = json.loads(self.path.read_text())
            for row in stored.get("clients", []):
                usage = Usage(**row.pop("usage", {}))
                client = Client(**row, usage=usage)
                self.clients[client.id] = client
            if "days" in stored:
                self.days = stored["days"]
            else:
                # Carry forward legacy counts once; devices were not recorded here.
                for client in self.clients.values():
                    for day, usage in client.usage.days.items():
                        total = self.days.setdefault(day, {"requests": 0, "audio_seconds": 0.0})
                        total["requests"] += usage.get("requests", 0)
                        total["audio_seconds"] += usage.get("audio_seconds", 0.0)
        else:
            self.data.mkdir(parents=True, exist_ok=True)
            old = self.data / "token"
            if old.exists() and (token := old.read_text().strip()):
                self.add_with_token("First client", "other", token)
                log(f"turned {old} into the first client")
        for client in [c for c in self.clients.values() if c.environment]:
            del self.clients[client.id]  # re-added from the environment below, or gone with it
        if token := env("OPERATOR_SERVER_TOKEN", "").strip():
            client = self.add_with_token("Environment (OPERATOR_SERVER_TOKEN)", "other", token, persist=False)
            client.environment = True
        self.save()

    def save(self) -> None:
        rows = [asdict(c) for c in self.clients.values() if not c.environment]
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps({"version": 1, "clients": rows, "days": self.days}, indent=1))
        tmp.chmod(0o600)
        tmp.replace(self.path)
        self.dirty_at = None

    def touch(self) -> None:
        """Usage changed: save soon (flush_if_due), not on every frame."""
        if self.dirty_at is None:
            self.dirty_at = time.monotonic()

    def flush_if_due(self) -> None:
        if self.dirty_at is not None and time.monotonic() - self.dirty_at >= USAGE_FLUSH:
            self.save()

    # MARK: Clients

    def add_with_token(self, name: str, kind: str, token: str, persist: bool = True) -> Client:
        client = Client(id=secrets.token_hex(6), name=name, kind=kind if kind in KINDS else "other",
                        token_sha256=digest(token), token_hint=token[:6], created_at=now())
        self.clients[client.id] = client
        if persist:
            self.save()
        return client

    def create(self, name: str, kind: str) -> tuple[Client, str]:
        """A new client and its token (shown once)."""
        token = secrets.token_hex(32)
        return self.add_with_token(name, kind, token), token

    def rotate(self, client: Client) -> str:
        token = secrets.token_hex(32)
        client.token_sha256, client.token_hint = digest(token), token[:6]
        self.save()
        return token

    def update(self, client: Client, name: str | None = None, kind: str | None = None) -> None:
        if name:
            client.name = name
        if kind in KINDS:
            client.kind = kind
        self.save()

    def revoke(self, client: Client) -> None:
        client.revoked_at = client.revoked_at or now()
        self.save()

    def delete(self, client: Client) -> None:
        self.clients.pop(client.id, None)
        self.save()

    def authenticate(self, token: str) -> Client | None:
        """The client with this token, unless revoked."""
        if not token:
            return None
        wanted = digest(token)
        for client in self.clients.values():
            if client.revoked_at is None and hmac.compare_digest(client.token_sha256, wanted):
                return client
        return None

    def seen(self, client: Client, address: str | None, *, connection: bool = False, request: bool = False, audio_seconds: float = 0.0) -> None:
        self.record_usage(request=request, audio_seconds=audio_seconds)
        client.last_seen_at = now()
        if address:
            client.usage.last_address = address
        usage = client.usage
        usage.connections += int(connection)
        usage.requests += int(request)
        usage.audio_seconds = round(usage.audio_seconds + audio_seconds, 3)
        if request or audio_seconds:
            day = usage.days.setdefault(today(), {"requests": 0, "audio_seconds": 0.0})
            day["requests"] += int(request)
            day["audio_seconds"] = round(day["audio_seconds"] + audio_seconds, 3)
            if len(usage.days) > DAYS_KEPT:
                for old in sorted(usage.days)[:-DAYS_KEPT]:
                    del usage.days[old]
        self.touch()

    def record_usage(self, *, request: bool = False, audio_seconds: float = 0.0) -> None:
        """All server traffic, independent of how the caller authenticated."""
        if not request and not audio_seconds:
            return
        total = self.days.setdefault(today(), {"requests": 0, "audio_seconds": 0.0})
        total["requests"] += int(request)
        # Round only when displayed: sub-millisecond frames must still accumulate.
        total["audio_seconds"] += audio_seconds
        for old in sorted(self.days)[:-DAYS_KEPT]:
            del self.days[old]
        self.touch()

    def totals_for(self, day: str) -> dict:
        """Server usage on one day, including signed-in devices."""
        total = self.days.get(day, {})
        return {"day": day, "requests": total.get("requests", 0),
                "audio_seconds": round(total.get("audio_seconds", 0.0), 3)}


def load_admin_token(data: Path) -> str:
    """OPERATOR_SERVER_ADMIN_TOKEN, else <data>/admin-token (made on the first start, 0600)."""
    if token := env("OPERATOR_SERVER_ADMIN_TOKEN", "").strip():
        return token
    path = data / "admin-token"
    if path.exists():
        return path.read_text().strip()
    data.mkdir(parents=True, exist_ok=True)
    token = secrets.token_hex(32)
    path.write_text(token + "\n")
    path.chmod(0o600)
    return token
