"""Notes for Operator's iPhone app (and later Operator on the Mac): a private list per user, kept in
`<data>/notes.sqlite3`. Apps make the id (a UUID), so a note made offline keeps its id when it
syncs. Routes on the OpenAI-compatible port, with a client token as `Authorization: Bearer`:

- `GET /v1/notes` lists live notes, newest first; `?since=<server time>` lists every note changed
  after that time, deleted ones too (`deleted_at` set), so an app can sync. Answers
  `{"notes": [...], "now": <server time>}`; the app sends `now` as the next `since`.
- `PUT /v1/notes/{id}` `{text, created_at?, language?, audio_seconds?}` makes or replaces a note.
- `DELETE /v1/notes/{id}` marks it deleted (kept, so other apps learn of it).

Times are Unix seconds (float). The server sets `updated_at`; the last write wins.
"""
from __future__ import annotations

import sqlite3
import time
import uuid
from pathlib import Path

from aiohttp import web

from .platform import DeviceClient, Platform
from .store_scope import migrate, owner_for

class NoteStore:
    table = "notes"

    def __init__(self, data: Path):
        self.db = sqlite3.connect(data / "notes.sqlite3", check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.execute("""create table if not exists notes (
            id text primary key, text text not null, created_at real not null, updated_at real not null,
            deleted_at real, language text, audio_seconds real, client_id text)""")
        migrate(self.db, self.table, "id text, text text not null, created_at real not null, updated_at real not null, deleted_at real, language text, audio_seconds real, client_id text")
        self.db.execute("create index if not exists notes_updated on notes (owner, updated_at)")
        self.db.commit()

    def enable_history(self, platform: Platform) -> None:
        # Creating and seeding the pending table is one transaction. Its existence marks
        # the legacy import complete, even if delivery is interrupted before the first flush.
        with self.db:
            self.db.execute("begin immediate")
            if not self.db.execute("select 1 from sqlite_master where type='table' and name='pending_history'").fetchone():
                self.db.execute("""create table pending_history (device_id integer, id text, text text not null,
                    created_at real, language text, audio_seconds real, primary key (device_id, id))""")
                self.db.execute("""insert or replace into pending_history
                    select cast(substr(client_id, 8) as integer), id, text, created_at, language, audio_seconds
                    from notes where deleted_at is null and client_id glob 'device-[0-9]*'
                    and substr(client_id, 8) not glob '*[^0-9]*'""")
        platform.saved_notes = self

    def queue_history(self, platform: Platform) -> None:
        # Leave unfinished work here until the outbox commit succeeds. A crash between
        # commits repeats the same source ID; the web platform upserts it.
        if self.db.execute("select 1 from pending_history limit 1").fetchone() is None:
            return
        with self.db:
            self.db.execute("begin immediate")
            for row in self.db.execute("select * from pending_history limit 100").fetchall():
                if not platform.add_transcript(row["device_id"], row["text"], source_id=f"saved-{row['id']}",
                                               created_at=row["created_at"], language=row["language"],
                                               audio_seconds=row["audio_seconds"]):
                    break
                self.db.execute("delete from pending_history where device_id = ? and id = ?", (row["device_id"], row["id"]))

    @staticmethod
    def now() -> float:
        return round(time.time(), 6)

    def list(self, owner: str, since: float | None = None) -> list[dict]:
        if since is None:
            rows = self.db.execute("select * from notes where owner = ? and deleted_at is null order by created_at desc", (owner,))
        else:
            rows = self.db.execute("select * from notes where owner = ? and updated_at > ? order by updated_at", (owner, since))
        return [{key: row[key] for key in row.keys() if key != "owner"} for row in rows]

    def get(self, owner: str, note_id: str) -> dict | None:
        row = self.db.execute("select * from notes where owner = ? and id = ?", (owner, note_id)).fetchone()
        return {key: row[key] for key in row.keys() if key != "owner"} if row else None

    def put(self, owner: str, note_id: str, text: str, client_id: str | None, created_at: float | None = None,
            language: str | None = None, audio_seconds: float | None = None,
            history_device: int | None = None) -> dict:
        now = self.now()
        with self.db:
            old = self.get(owner, note_id)
            created = old["created_at"] if old else (created_at or now)
            self.db.execute("""insert into notes (owner, id, text, created_at, updated_at, deleted_at, language, audio_seconds, client_id)
                values (?, ?, ?, ?, ?, null, ?, ?, ?)
                on conflict (owner, id) do update set text = excluded.text, updated_at = excluded.updated_at, deleted_at = null,
                language = coalesce(excluded.language, notes.language),
                audio_seconds = coalesce(excluded.audio_seconds, notes.audio_seconds)""",
                            (owner, note_id, text, created, now, language, audio_seconds, client_id))
            if history_device is not None and text.strip():
                self.db.execute("""insert or replace into pending_history
                    select ?, id, text, created_at, language, audio_seconds from notes where owner = ? and id = ?""",
                    (history_device, owner, note_id))
        return self.get(owner, note_id)

    def delete(self, owner: str, note_id: str) -> dict | None:
        now = self.now()
        self.db.execute("update notes set deleted_at = ?, updated_at = ?, text = '' where owner = ? and id = ? and deleted_at is null",
                        (now, now, owner, note_id))
        self.db.commit()
        return self.get(owner, note_id)


def add_routes(application: web.Application, server, authorized, error) -> None:
    store = NoteStore(Path(server.clients.data))
    if server.platform is not None:
        store.enable_history(server.platform)

    def client_id(client) -> str | None:
        return None if client is True else client.id

    def valid_id(note_id: str) -> bool:
        try:
            uuid.UUID(note_id)
            return True
        except ValueError:
            return False

    async def list_notes(request: web.Request) -> web.Response:
        client = await authorized(request)
        if client is None:
            return error(401, "wrong, revoked or missing token (an Operator server client token)")
        since = request.query.get("since")
        try:
            notes = store.list(owner_for(store, client), float(since) if since else None)
        except ValueError:
            return error(400, "since must be a number (Unix seconds)")
        return web.json_response({"notes": notes, "now": store.now()})

    async def put_note(request: web.Request) -> web.Response:
        client = await authorized(request)
        if client is None:
            return error(401, "wrong, revoked or missing token (an Operator server client token)")
        note_id = request.match_info["id"].lower()
        if not valid_id(note_id):
            return error(400, "the note id must be a UUID")
        try:
            body = await request.json()
            text = body["text"]
            assert isinstance(text, str)
            created_at = float(body["created_at"]) if body.get("created_at") is not None else None
            audio_seconds = float(body["audio_seconds"]) if body.get("audio_seconds") is not None else None
        except Exception:
            return error(400, "expected JSON {text, created_at?, language?, audio_seconds?}")
        language = str(body["language"]) if body.get("language") else None
        device_id = client.device_id if isinstance(client, DeviceClient) and server.platform is not None else None
        note = store.put(owner_for(store, client), note_id, text, client_id(client), created_at, language, audio_seconds,
                         history_device=device_id)
        return web.json_response(note)

    async def delete_note(request: web.Request) -> web.Response:
        client = await authorized(request)
        if client is None:
            return error(401, "wrong, revoked or missing token (an Operator server client token)")
        note = store.delete(owner_for(store, client), request.match_info["id"].lower())
        if note is None:
            return error(404, "no such note")
        return web.json_response(note)

    application.router.add_get("/v1/notes", list_notes)
    application.router.add_put("/v1/notes/{id}", put_note)
    application.router.add_delete("/v1/notes/{id}", delete_note)
