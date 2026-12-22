"""Private sync ownership. Old device rows are claimed only by that authenticated device."""
from __future__ import annotations

import time

from .platform import DeviceClient


def legacy_owner(client_id: str | None) -> str:
    return f"client:{client_id}" if client_id else "open"


def owner_for(store, client) -> str:
    if isinstance(client, DeviceClient):
        owner = client.user_key
        # A device token proves its user. Never guess owners for other or revoked devices.
        with store.db:
            store.db.execute(f"""update {store.table} set owner = ?, updated_at = ? where owner = ?
                and id not in (select id from {store.table} where owner = ?)""",
                (owner, round(time.time(), 6), legacy_owner(client.id), owner))
        return owner
    return "open" if client is True else legacy_owner(client.id)


def migrate(db, table: str, columns: str) -> None:
    """Replace the global UUID key transactionally; keep unattributed rows isolated."""
    if any(row[1] == "owner" for row in db.execute(f"pragma table_info({table})")):
        return
    names = [row[1] for row in db.execute(f"pragma table_info({table})")]
    with db:
        db.execute("begin")
        db.execute(f"alter table {table} rename to {table}_unscoped")
        db.execute(f"create table {table} (owner text not null, {columns}, primary key (owner, id))")
        joined = ', '.join(names)
        db.execute(f"""insert into {table} (owner, {joined})
            select case when client_id is null then 'open' else 'client:' || client_id end,
            {joined} from {table}_unscoped""")
        db.execute(f"drop table {table}_unscoped")
