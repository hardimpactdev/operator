#!/usr/bin/env python3
"""Exercise a running Operator. --record captures a short mic clip
without paste. The token comes from the app's control.json (or --token).

By default no request can open the website prompt: browser-style checks use the token, a null
origin, unknown routes or bad preflights. --allowed ORIGIN checks an origin already on the
allowed list (no token: 200/204 with that origin in CORS); --refused ORIGIN one that Operator
refuses at once (denied this session, or asking is off)."""
import argparse
import json
import time
import urllib.error
import urllib.request
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--record", action="store_true")
parser.add_argument("--token", help="default: the token in the app's control.json")
parser.add_argument("--allowed", action="append", default=[], metavar="ORIGIN", help="an origin on the allowed list")
parser.add_argument("--refused", action="append", default=[], metavar="ORIGIN", help="an origin Operator refuses without asking")
parser.add_argument("--home", type=Path, default=Path.home(), help="the app's home (a scratch HOME for end-to-end runs)")
args = parser.parse_args()
CONFIG = args.home / "Library/Application Support" / "com.nckrtl.operator" / "control.json"
SAVED = json.loads(CONFIG.read_text())
# Settings → Local API → Port, else the product's default.
PORT = SAVED.get("port") or 12321
BASE = f"http://127.0.0.1:{PORT}"
TOKEN = args.token or SAVED["token"]
AUTH = {"Authorization": f"Bearer {TOKEN}"}


def request(path, method="GET", body=None, headers=None, expected=200, auth=True, cors=None):
    """cors: the Access-Control-Allow-Origin the response must carry (None: none)."""
    data = None if body is None else body.encode()
    # A CORS preflight never carries the token; every other request does unless auth=False.
    sent = {**(AUTH if auth and method != "OPTIONS" else {}), **(headers or {})}
    req = urllib.request.Request(BASE + path, data=data, method=method, headers=sent)
    try:
        response = urllib.request.urlopen(req, timeout=75)
    except urllib.error.HTTPError as error:
        response = error
    with response:
        result = {} if response.status == 204 else json.load(response)
        assert response.status == expected, (path, response.status, result)
        assert response.headers.get("Access-Control-Allow-Origin") == cors, (path, dict(response.headers))
        assert "*" not in (response.headers.get("Access-Control-Allow-Origin") or "")
        assert response.headers.get("Vary", "").startswith("Origin"), dict(response.headers)
    return result


def wait_for(status, timeout=45):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        result = request("/status")
        assert not result.get("error"), result
        if result["status"] == status:
            return result
        time.sleep(0.15)
    raise AssertionError(f"Did not reach {status}: {result}")


assert oct(CONFIG.stat().st_mode & 0o777) == "0o600" or args.token, f"{CONFIG} must be private (0600)"
# Without the token, or with a wrong one: 401, for every route.
for path, method in [("/status", "GET"), ("/dictate", "POST"), ("/dictate/start", "POST"), ("/dictate-stop", "POST"), ("/missing", "GET")]:
    request(path, method, auth=False, expected=401)
    request(path, method, auth=False, headers={"Authorization": "Bearer " + "0" * 64}, expected=401)
request("/status", auth=False, headers={"X-Operator-Token": TOKEN})
print("Token checks passed: 401 without or with a wrong token; Bearer and X-Operator-Token accepted.", flush=True)
# Browser paths that never prompt. With the token any origin gets in, named in CORS.
for origin in ["https://annotate.example.test", "https://example.com", "http://tool.test:8000"]:
    request("/status", headers={"Origin": origin}, cors=origin)
null = request("/dictate", "POST", auth=False, headers={"Origin": "null"}, expected=403)
assert null["error"] == "origin_not_allowed", null
request("/status", auth=False, headers={"Origin": "chrome-extension://abcdef"}, expected=403)
# Unknown routes and methods from an unknown website: refused without a prompt.
request("/missing", auth=False, headers={"Origin": "http://unknown-route.invalid"}, expected=403, cors="http://unknown-route.invalid")
request("/dictate", auth=False, headers={"Origin": "http://wrong-method.invalid"}, expected=403, cors="http://wrong-method.invalid")
request("/dictate", "OPTIONS", headers={"Origin": "http://bad-preflight.invalid", "Access-Control-Request-Method": "DELETE"}, expected=403)
request("/missing", "OPTIONS", headers={"Origin": "http://bad-preflight.invalid", "Access-Control-Request-Method": "POST"}, expected=404)
for origin in args.allowed:
    request("/status", auth=False, headers={"Origin": origin}, cors=origin)
    request("/dictate", "OPTIONS", headers={"Origin": origin, "Access-Control-Request-Method": "POST", "Access-Control-Request-Headers": "content-type, authorization", "Access-Control-Request-Private-Network": "true"}, expected=204, cors=origin)
for origin in args.refused:
    refused = request("/status", auth=False, headers={"Origin": origin}, expected=403, cors=origin)
    assert refused["error"] in ("origin_denied", "origin_not_allowed") and refused["origin"] == origin, refused
print(f"Origin checks passed: token + origin, null and extension origins, no prompt for unknown routes; {len(args.allowed)} allowed, {len(args.refused)} refused.", flush=True)
initial = request("/status")
print("Initial state:", json.dumps(initial), flush=True)
request("/dictate", expected=405)
request("/dictate-stop", expected=405)
request("/dictate", "POST", headers={"Host": f"example.com:{PORT}"}, expected=403)
request("/dictate", "POST", '{"paste":"false"}', expected=400)
request("/dictate", "POST", '{"unknown":true}', expected=400)
request("/missing", expected=404)
print("Method, host, JSON and unknown-route checks passed.", flush=True)
if args.record:
    assert initial["status"] in ("idle", "ready", "loading"), "Do not interrupt a user's active recording."
    try:
        started = request("/dictate", "POST", '{"paste":false}', headers={"Origin": "https://annotate.example.test", "Content-Type": "application/json"}, expected=202, cors="https://annotate.example.test")
        assert started["status"] == "arming", "Model preparation must not gate microphone arming."
        wait_for("recording")
        request("/dictate/start", "POST", expected=200)
        time.sleep(0.7)
        request("/dictate/stop", "POST", expected=202)
        wait_for("ready")
        request("/dictate/stop", "POST", expected=202)
        assert request("/status")["status"] == "ready"
        print("Live immediate arming, start, repeated start, stop and transcription passed.", flush=True)
    finally:
        request("/dictate/stop", "POST", expected=202)
