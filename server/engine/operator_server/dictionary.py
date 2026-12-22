"""Dictionary words for Operator's apps: a private list per user, kept in `<data>/dictionary.sqlite3`.

The same sync as notes (notes.py). Apps make the id (a UUID). Routes on the OpenAI-compatible
port, with a client or device token as `Authorization: Bearer`:

- `GET /v1/dictionary` lists live words; `?since=<server time>` lists every word changed after
  that time, deleted ones too (`deleted_at` set). Answers `{"words": [...], "now": <server time>}`.
- `PUT /v1/dictionary/{id}` `{word, apps?}` makes or replaces a word. `apps` is `[{id, name}]`;
  missing or empty means the word is used in every app.
- `DELETE /v1/dictionary/{id}` marks it deleted (kept, so other apps learn of it).

A word is at most 80 characters. At most 300 live words per owner. The last write wins.
"""
from __future__ import annotations

import json
import sqlite3
import time
import uuid
from pathlib import Path

from aiohttp import web

from .store_scope import migrate, owner_for

STORED_LIMIT = 300


def clean_word(value: str) -> str:
    return " ".join(value.split())[:80]


class DictionaryStore:
    table = "words"

    def __init__(self, data: Path):
        self.db = sqlite3.connect(data / "dictionary.sqlite3", check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.execute("""create table if not exists words (
            id text primary key, word text not null, apps text not null, updated_at real not null,
            deleted_at real, client_id text)""")
        migrate(self.db, self.table, "id text, word text not null, apps text not null, updated_at real not null, deleted_at real, client_id text")
        self.db.execute("create index if not exists words_updated on words (owner, updated_at)")
        self.db.commit()

    @staticmethod
    def now() -> float:
        return round(time.time(), 6)

    def list(self, owner: str, since: float | None = None) -> list[dict]:
        if since is None:
            rows = self.db.execute("select * from words where owner = ? and deleted_at is null order by word", (owner,))
        else:
            rows = self.db.execute("select * from words where owner = ? and updated_at > ? order by updated_at", (owner, since))
        return [self.out(row) for row in rows]

    def get(self, owner: str, word_id: str) -> dict | None:
        row = self.db.execute("select * from words where owner = ? and id = ?", (owner, word_id)).fetchone()
        return self.out(row) if row else None

    @staticmethod
    def out(row: sqlite3.Row) -> dict:
        item = dict(row)
        item.pop("owner", None)
        try:
            apps = json.loads(item["apps"])
        except (TypeError, json.JSONDecodeError):
            apps = []
        item["apps"] = apps if isinstance(apps, list) else []
        return item

    def live_count(self, owner: str) -> int:
        return self.db.execute("select count(*) from words where owner = ? and deleted_at is null", (owner,)).fetchone()[0]

    def duplicate(self, owner: str, word: str, word_id: str) -> bool:
        key = word.casefold()
        for row in self.db.execute("select id, word from words where owner = ? and deleted_at is null and id != ?", (owner, word_id)):
            if row["word"].casefold() == key:
                return True
        return False

    def put(self, owner: str, word_id: str, word: str, apps: list, client_id: str | None) -> dict:
        now = self.now()
        old = self.db.execute("select id from words where owner = ? and id = ?", (owner, word_id)).fetchone()
        self.db.execute("""insert into words (owner, id, word, apps, updated_at, deleted_at, client_id)
            values (?, ?, ?, ?, ?, null, ?)
            on conflict (owner, id) do update set word = excluded.word, apps = excluded.apps,
            updated_at = excluded.updated_at, deleted_at = null""",
                        (owner, word_id, word, json.dumps(apps), now, client_id))
        self.db.commit()
        stored = self.get(owner, word_id)
        assert stored is not None
        stored["_created"] = old is None
        return stored

    def delete(self, owner: str, word_id: str) -> dict | None:
        now = self.now()
        self.db.execute("update words set deleted_at = ?, updated_at = ?, word = '' where owner = ? and id = ? and deleted_at is null",
                        (now, now, owner, word_id))
        self.db.commit()
        return self.get(owner, word_id)


def apps_of(body) -> list | None:
    raw = body.get("apps", [])
    if raw is None:
        return []
    if not isinstance(raw, list) or len(raw) > 30:
        return None
    apps = []
    seen = set()
    for item in raw:
        if not isinstance(item, dict):
            return None
        app_id = item.get("id")
        name = item.get("name")
        if not isinstance(app_id, str) or not isinstance(name, str):
            return None
        app_id, name = app_id.strip()[:200], " ".join(name.split())[:80]
        if not app_id or not name or app_id in seen:
            continue
        seen.add(app_id)
        apps.append({"id": app_id, "name": name})
    return apps


def add_routes(application: web.Application, server, authorized, error) -> DictionaryStore:
    store = DictionaryStore(Path(server.clients.data))

    def client_id(client) -> str | None:
        return None if client is True else client.id

    def valid_id(word_id: str) -> bool:
        try:
            uuid.UUID(word_id)
            return True
        except ValueError:
            return False

    async def list_words(request: web.Request) -> web.Response:
        client = await authorized(request)
        if client is None:
            return error(401, "wrong, revoked or missing token (an Operator server client token)")
        since = request.query.get("since")
        try:
            words = store.list(owner_for(store, client), float(since) if since else None)
        except ValueError:
            return error(400, "since must be a number (Unix seconds)")
        return web.json_response({"words": words, "now": store.now()})

    async def put_word(request: web.Request) -> web.Response:
        client = await authorized(request)
        if client is None:
            return error(401, "wrong, revoked or missing token (an Operator server client token)")
        word_id = request.match_info["id"].lower()
        if not valid_id(word_id):
            return error(400, "the word id must be a UUID")
        try:
            body = await request.json()
            word = clean_word(body["word"])
            assert isinstance(body["word"], str) and word
        except Exception:
            return error(400, "expected JSON {word, apps?}")
        apps = apps_of(body)
        if apps is None:
            return error(400, "apps must be a list of {id, name}")
        owner = owner_for(store, client)
        if store.duplicate(owner, word, word_id):
            return error(409, f"“{word}” is already in the dictionary.")
        existing = store.get(owner, word_id)
        if (existing is None or existing["deleted_at"] is not None) and store.live_count(owner) >= STORED_LIMIT:
            return error(409, "The dictionary holds up to 300 words.")
        stored = store.put(owner, word_id, word, apps, client_id(client))
        stored.pop("_created", None)
        return web.json_response(stored)

    async def delete_word(request: web.Request) -> web.Response:
        client = await authorized(request)
        if client is None:
            return error(401, "wrong, revoked or missing token (an Operator server client token)")
        word = store.delete(owner_for(store, client), request.match_info["id"].lower())
        if word is None or word["deleted_at"] is None:
            return error(404, "no such word")
        return web.json_response(word)

    application.router.add_get("/v1/dictionary", list_words)
    application.router.add_put("/v1/dictionary/{id}", put_word)
    application.router.add_delete("/v1/dictionary/{id}", delete_word)
    async def close_store(_):
        store.db.close()
    application.on_cleanup.append(close_store)
    return store
