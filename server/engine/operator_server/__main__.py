"""python -m operator_server [--host 0.0.0.0] [--port 12330]   run the server
python -m operator_server --create-client NAME [--kind operator|diction|gateway|other]   print a new client's token
python -m operator_server --list-clients | --print-admin-token

The client commands go through the running server's admin API (so its store stays the one
truth), or edit <OPERATOR_SERVER_DATA>/clients.json directly when no server runs.

Environment: OPERATOR_SERVER_DATA (default /data), OPERATOR_SERVER_NAME (shown in Operator; default the
host name), OPERATOR_SERVER_OPENAI_PORT (12331; the OpenAI-compatible API, openai_api.py; 0: off),
OPERATOR_SERVER_OPENAI_AUTH (off: no client token needed there), OPERATOR_SERVER_ADMIN_HOST
(127.0.0.1) and OPERATOR_SERVER_ADMIN_PORT (12339; 0: off), OPERATOR_SERVER_ADMIN_TOKEN (else
<data>/admin-token), OPERATOR_SERVER_TOKEN (an extra, unrevocable client), OPERATOR_SERVER_PLATFORM_URL (the web platform that
signs devices in; device tokens `drd_…` work only with it), HF_HOME (the model cache).
"""
import argparse
import asyncio
import json
import socket
import sys
import urllib.error
import urllib.request
from pathlib import Path

from .environment import env
from .clients import KINDS, ClientStore, load_admin_token
from .platform import Platform
from .common import log
from .server import OperatorServer


def admin_call(port: int, token: str, method: str, path: str, body: dict | None = None):
    """The running server's admin API; None when no server answers."""
    request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method,
                                     data=None if body is None else json.dumps(body).encode(),
                                     headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=3) as response:
            return json.loads(response.read() or b"null")
    except (urllib.error.URLError, ConnectionError, TimeoutError):
        return None


def main() -> None:
    parser = argparse.ArgumentParser(prog="operator_server")
    parser.add_argument("--host", default=env("OPERATOR_SERVER_HOST", "0.0.0.0"))
    parser.add_argument("--port", type=int, default=int(env("OPERATOR_SERVER_PORT", "12330")))
    parser.add_argument("--openai-port", type=int, default=int(env("OPERATOR_SERVER_OPENAI_PORT", "12331")),
                        help="OpenAI-compatible transcription (other dictation apps); 0 turns it off")
    parser.add_argument("--admin-host", default=env("OPERATOR_SERVER_ADMIN_HOST", "127.0.0.1"))
    parser.add_argument("--admin-port", type=int, default=int(env("OPERATOR_SERVER_ADMIN_PORT", "12339")),
                        help="the admin API for the web UI; 0 turns it off")
    parser.add_argument("--create-client", metavar="NAME", help="make a client and print its token")
    parser.add_argument("--kind", default="other", choices=KINDS)
    parser.add_argument("--list-clients", action="store_true")
    parser.add_argument("--print-admin-token", action="store_true")
    args = parser.parse_args()
    data = Path(env("OPERATOR_SERVER_DATA", "/data"))
    admin_token = load_admin_token(data)

    if args.print_admin_token:
        print(admin_token)
        return
    if args.create_client:
        answer = admin_call(args.admin_port, admin_token, "POST", "/admin/clients", {"name": args.create_client, "kind": args.kind})
        token = answer["token"] if answer else ClientStore(data).create(args.create_client, args.kind)[1]
        print(token)
        return
    if args.list_clients:
        answer = admin_call(args.admin_port, admin_token, "GET", "/admin/clients")
        rows = answer["clients"] if answer else [c.public() for c in ClientStore(data).clients.values()]
        for c in rows:
            state = "revoked" if c["revoked_at"] else f"{c.get('live_connections', 0)} live"
            print(f"{c['id']}  {c['name']}  ({c['kind']}, token {c['token_hint']}…, {state})")
        return

    log("starting")
    import torch

    from . import models as model_code
    from . import settings
    from .models import Models, download  # torch: not needed for the client commands
    clients = ClientStore(data)
    download()
    mode = settings.weight_mode(data)
    card = torch.cuda.get_device_properties(0).total_memory
    model_code.WEIGHTS, reason = settings.resolve(mode, card)
    log(f"weights: {model_code.WEIGHTS} ({reason})")
    models = Models()
    models.weights = {"mode": mode, "active": model_code.WEIGHTS, "reason": reason,
                      "fixed": settings.fixed_weights() is not None, "card_gb": round(card / 1e9, 1)}
    models.warm_up()
    platform_url = env("OPERATOR_SERVER_PLATFORM_URL", "").strip()
    platform = Platform(platform_url, admin_token, data) if platform_url else None
    server = OperatorServer(models, clients, env("OPERATOR_SERVER_NAME") or socket.gethostname(), admin_token, platform)
    asyncio.run(server.listen(args.host, args.port, args.openai_port, args.admin_host, args.admin_port))


if __name__ == "__main__":
    sys.exit(main())
