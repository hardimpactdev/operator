"""The admin API for the web UI (server/web) and scripts: clients and status. It listens on
127.0.0.1 by default (OPERATOR_SERVER_ADMIN_HOST, OPERATOR_SERVER_ADMIN_PORT 12339) and needs the admin
token as `Authorization: Bearer` (OPERATOR_SERVER_ADMIN_TOKEN, else <data>/admin-token).

GET    /admin/status                    server, version, models, GPU memory, uptime, connections, today's usage,
                                        model calls of the last 15 minutes (queue wait and run time per kind)
GET    /admin/clients                   every client (no token hashes), with live connections
POST   /admin/clients {name, kind}      a new client; the answer holds its token, once
PATCH  /admin/clients/{id} {name, kind}
POST   /admin/clients/{id}/rotate       a new token (old one stops at once; open connections close)
POST   /admin/clients/{id}/revoke       the token stops working; open connections close
POST   /admin/devices/{id}/disconnect   a device signed out on the platform: its token and connections end now
GET    /admin/settings                  the model precision (settings.py)
PUT    /admin/settings {weights}        auto|bf16|int8; restarts the engine when what loads changes
DELETE /admin/clients/{id}              revoked first, then removed
"""
from __future__ import annotations

import asyncio
import hmac
import time

from aiohttp import web

from . import settings
from .clients import KINDS, today
from .common import log
from .server import PROTOCOL, STATS_WINDOW, VERSION


def app(server) -> web.Application:
    def authorized(request: web.Request) -> bool:
        given = server.bearer(request.headers.get("Authorization", ""))
        return bool(given) and bool(server.admin_token) and hmac.compare_digest(given.encode(), server.admin_token.encode())

    def error(status: int, message: str) -> web.Response:
        return web.json_response({"error": {"message": message}}, status=status)

    @web.middleware
    async def guard(request: web.Request, handler):
        if not authorized(request):
            return error(401, "wrong or missing admin token")
        return await handler(request)

    def find(request: web.Request):
        return server.clients.clients.get(request.match_info["id"])

    def shown(client) -> dict:
        return client.public(live=server.live_count(client.id))

    async def status(request: web.Request) -> web.Response:
        models = server.models
        gpu = models.gpu_memory() if hasattr(models, "gpu_memory") else None
        return web.json_response({
            "server": server.name, "version": VERSION, "protocol": PROTOCOL,
            "uptime_seconds": round(time.time() - server.started_at),
            "models": {"speech": "cohere-transcribe", "detector": "cohere-transcribe", "decisions": list(models.deciders)},
            "gpu": gpu,
            "connections": sum(len(c) for c in server.live.values()),
            "clients": len(server.clients.clients),
            "active_clients": sum(1 for c in server.clients.clients.values() if c.revoked_at is None),
            "today": server.clients.totals_for(today()),
            "performance": {"window_seconds": round(STATS_WINDOW), "calls": server.stats.summary()},
            "weights": getattr(models, "weights", None),
        })

    async def get_settings(request: web.Request) -> web.Response:
        return web.json_response({"weights": getattr(server.models, "weights", None), "weight_modes": list(settings.WEIGHT_MODES)})

    async def put_settings(request: web.Request) -> web.Response:
        """Saves the model precision; when that changes what loads, the engine restarts (Docker starts
        it again) and devices use their local models for the minute the models take to load."""
        body = await request.json()
        mode = body.get("weights") if isinstance(body, dict) else None
        if mode not in settings.WEIGHT_MODES:
            return error(422, f"weights must be one of {', '.join(settings.WEIGHT_MODES)}")
        current = getattr(server.models, "weights", None) or {}
        if current.get("fixed"):
            return error(409, "OPERATOR_SERVER_WEIGHTS sets the precision on this server")
        data = server.clients.data
        stored = settings.load(data)
        stored["weights"] = mode
        settings.save(data, stored)
        active, reason = settings.resolve(mode, int(current.get("card_gb", 0) * 1e9))
        restart = active != current.get("active")
        log(f"admin: model precision {mode} ({reason}){'; restarting' if restart else ''}")
        if restart:
            asyncio.get_running_loop().call_later(0.5, server.exit, f"model precision changed to {active}")
        return web.json_response({"weights": {**current, "mode": mode}, "restart": restart})

    async def clients(request: web.Request) -> web.Response:
        rows = sorted(server.clients.clients.values(), key=lambda c: c.created_at)
        return web.json_response({"clients": [shown(c) for c in rows], "kinds": list(KINDS)})

    async def create(request: web.Request) -> web.Response:
        body = await request.json()
        name = str(body.get("name") or "").strip()
        if not name:
            return error(422, "a client needs a name")
        client, token = server.clients.create(name, str(body.get("kind") or "other"))
        log(f"admin: made client {client.name} ({client.kind})")
        return web.json_response({"client": shown(client), "token": token}, status=201)

    async def update(request: web.Request) -> web.Response:
        client = find(request)
        if client is None:
            return error(404, "no such client")
        body = await request.json()
        server.clients.update(client, name=str(body.get("name") or "").strip() or None, kind=body.get("kind"))
        return web.json_response({"client": shown(client)})

    async def rotate(request: web.Request) -> web.Response:
        client = find(request)
        if client is None:
            return error(404, "no such client")
        if client.environment:
            return error(409, "the environment client's token comes from OPERATOR_SERVER_TOKEN")
        token = server.clients.rotate(client)
        await server.disconnect(client.id)
        return web.json_response({"client": shown(client), "token": token})

    async def revoke(request: web.Request) -> web.Response:
        client = find(request)
        if client is None:
            return error(404, "no such client")
        if client.environment:
            return error(409, "the environment client goes away with OPERATOR_SERVER_TOKEN")
        server.clients.revoke(client)
        await server.disconnect(client.id)
        log(f"admin: revoked client {client.name}")
        return web.json_response({"client": shown(client)})

    async def delete(request: web.Request) -> web.Response:
        client = find(request)
        if client is None:
            return error(404, "no such client")
        if client.environment:
            return error(409, "the environment client goes away with OPERATOR_SERVER_TOKEN")
        server.clients.revoke(client)
        await server.disconnect(client.id)
        server.clients.delete(client)
        return web.Response(status=204)

    async def disconnect_device(request: web.Request) -> web.Response:
        """The platform signed a device out: forget its token now and close its connections."""
        try:
            device_id = int(request.match_info["id"])
        except ValueError:
            return error(404, "no such device")
        if server.platform is not None:
            server.platform.forget(device_id)
        await server.disconnect(f"device-{device_id}")
        return web.json_response({"ok": True})

    application = web.Application(middlewares=[guard])
    application.router.add_get("/admin/status", status)
    application.router.add_get("/admin/clients", clients)
    application.router.add_post("/admin/clients", create)
    application.router.add_patch("/admin/clients/{id}", update)
    application.router.add_post("/admin/clients/{id}/rotate", rotate)
    application.router.add_post("/admin/clients/{id}/revoke", revoke)
    application.router.add_delete("/admin/clients/{id}", delete)
    application.router.add_post("/admin/devices/{id}/disconnect", disconnect_device)
    application.router.add_get("/admin/settings", get_settings)
    application.router.add_put("/admin/settings", put_settings)
    return application


async def start(server, host: str, port: int) -> web.AppRunner:
    runner = web.AppRunner(app(server), access_log=None)
    await runner.setup()
    await web.TCPSite(runner, host, port).start()
    log(f"admin API on {host}:{port}")
    return runner
