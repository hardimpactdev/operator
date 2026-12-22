"""End-to-end stop-to-text on the stream route (`live: false`, as the iPhone with Stream text off and its notes),
one source tree per run. The real openai_api handler and the real Gemma run here. Cohere does not fit beside
Gemma and the live server within the free GPU memory, so its calls are replayed: the text main gave for exactly
that audio, after a wait of the time this source tree's Cohere took for that pass (cohere.py, same GPU).

Each clip is streamed up to every pause (0.8 s, the default), the server gets the time to finish what it does at
a pause (in a real recording the talking goes on meanwhile), then the rest and the stop are sent at once.
Stop-to-text is the time from the stop message to the result."""
import asyncio, json, os, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace

os.environ["OPERATOR_SERVER_SPEECH"] = "off"
from h import *
import aiohttp
from items import items
from operator_server import models as M, openai_api
from operator_server.platform import DeviceClient
from operator_server.server import Dictations

TAG = sys.argv[1] if len(sys.argv) > 1 else "run"
t0 = now()
real = M.Models()
t1 = now()
real.warm_up()
print(f"[{SRC}] gemma load {t1 - t0:.1f} s, warm-up {now() - t1:.1f} s, graphs {len(real.decider(None).graph.graphs)}")
mem("after warm-up")
texts = json.load(open(PRIVATE + "/main_ref.json"))
cohere = json.load(open(f"/out/cohere_{SRC}.json"))["passes"]
state = {"clip": None, "lang": None, "calls": 0, "busy": 0, "last": 0.0}


class Replay:
    """Gemma for real; Cohere's text and time from the recorded passes of this source tree."""

    def decider(self, key):
        return real.decider(key)

    def sync(self):
        real.sync()

    def transcribe_auto(self, audio, language, mode="clean", session=None):
        key = f"{state['clip']}:{audio.size}"
        time.sleep(cohere[state["clip"]][str(audio.size)]["ms"] / 1000)
        state["calls"] += 1
        return texts[key]["text"], language or state["lang"]


if hasattr(M.Models, "transcribe_session"):
    Replay.transcribe_session = lambda self, cancelled=None: object()
executor = ThreadPoolExecutor(max_workers=1)


async def run(fn, *args):
    """As OperatorServer.run: one call at a time on the GPU thread, timed with the GPU done."""
    def timed():
        started = time.perf_counter()
        result = fn(*args)
        real.sync()
        return result, time.perf_counter() - started
    state["busy"] += 1
    try:
        return await asyncio.get_running_loop().run_in_executor(executor, timed)
    finally:
        state["busy"] -= 1
        state["last"] = time.perf_counter()


async def settle():
    """Until the server has been idle for 60 ms (a pause's work is a chain of calls)."""
    await asyncio.sleep(0.03)
    while state["busy"] or time.perf_counter() - state["last"] < 0.06:
        await asyncio.sleep(0.01)


async def main():
    tmp = tempfile.mkdtemp()

    async def identify(token):
        return DeviceClient(1, "Phone", 11, "A", "Team")

    server = SimpleNamespace(clients=SimpleNamespace(data=Path(tmp)), models=Replay(), identify=identify, run=run,
                             seen=lambda *a, **k: None, dictations=Dictations(), platform=None)
    runner = await openai_api.start(server, "127.0.0.1", 0)
    url = f"http://127.0.0.1:{runner.addresses[0][1]}/v1/stream"
    data = items()
    out = {}
    async with aiohttp.ClientSession() as http:
        async def dictate(name, lang, audio, points, start):
            state.update(clip=name, lang=lang)
            pcm = (audio * 32768).round().astype("<i2")
            assert np.array_equal(pcm.astype(np.float32) * (1 / 32768), audio)
            async with http.ws_connect(url, headers={"Authorization": "a"}, max_msg_size=64 << 20) as ws:
                await ws.receive_json()
                await ws.send_json({"type": "start", "live": False, "language": lang, **start})
                at = 0
                for point in points:
                    await ws.send_bytes(pcm[at:point].tobytes())
                    at = point
                    await settle()
                before = state["calls"]
                await ws.send_bytes(pcm[at:].tobytes())
                sent = time.perf_counter()
                await ws.send_json({"type": "stop", "samples": int(pcm.size)})
                result = await ws.receive_json(timeout=120)
                took = (time.perf_counter() - sent) * 1000
                assert result["type"] == "result", result
                return result, took, state["calls"] - before

        for label, start in (("cleanup", {}), ("cleanup + message layout", {"layout": True}), ("cleanup + note layout", {"layout": True, "style": "note"})):
            rows = {}
            for name, lang, audio, points in data:
                await dictate(name, lang, audio, points, start)  # warm: prefixes
                runs = [await dictate(name, lang, audio, points, start) for _ in range(3)]
                result = runs[0][0]
                assert all(r[0]["text"] == result["text"] for r in runs)
                rows[name] = dict(sec=len(audio) / RATE, ms=min(r[1] for r in runs), text=result["text"], laid=result.get("layout"),
                                  cohere_at_stop=runs[0][2], pauses=len(points), server=result["seconds"] * 1000)
            out[label] = rows
            for grp in GROUPS + ("all",):
                ms = [r["ms"] for r in rows.values() if grp == "all" or group(r["sec"]) == grp]
                print(f"[{SRC}] stop-to-text, {label}, {grp}: n={len(ms)} median {med(ms):.1f} ms, p90 {pct(ms, .9):.1f} ms, sum {sum(ms):.0f} ms")
    await runner.cleanup()
    json.dump(out, open(f"{PRIVATE}/e2e_{SRC}_{TAG}.json", "w"))
    base = f"{PRIVATE}/e2e_main_{TAG}.json"
    if SRC != "main" and os.path.exists(base):
        main_rows = json.load(open(base))
        for label, rows in out.items():
            same = sum(rows[n]["text"] == main_rows[label][n]["text"] for n in rows)
            a = [main_rows[label][n]["ms"] for n in rows]; b = [rows[n]["ms"] for n in rows]
            print(f"[{SRC}] PARITY {label}: final text identical to main {same}/{len(rows)}; stop-to-text sum {sum(a):.0f} -> {sum(b):.0f} ms ({sum(a) / sum(b):.2f}x), "
                  f"median {med(a):.1f} -> {med(b):.1f}, p90 {pct(a, .9):.1f} -> {pct(b, .9):.1f}")
            for grp in GROUPS:
                a = [main_rows[label][n]["ms"] for n in rows if group(rows[n]["sec"]) == grp]; b = [rows[n]["ms"] for n in rows if group(rows[n]["sec"]) == grp]
                print(f"    {grp}: n={len(a)} median {med(a):.1f} -> {med(b):.1f} ms, p90 {pct(a, .9):.1f} -> {pct(b, .9):.1f}, sum {sum(a):.0f} -> {sum(b):.0f} ({sum(a) / sum(b):.2f}x)")
    mem("end")


asyncio.run(main())
