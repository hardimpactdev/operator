"""Paired Cohere benchmark, one source tree per run (OPV_SRC main or branch), 25 real clips.
cold: every clip from nothing. stream: a pass at every pause (0.8 s, the stream's default), then the stop.
Writes per-pass times for the end-to-end replay and prints the groups. Tokens are compared with main's."""
import copy, json, sys
from h import *
from items import items
from operator_server import models as M

m = load_cohere()
from operator_server.cohere_graph import GraphedCohere
t0 = now()
g = m.cohere_graph = GraphedCohere(m.cohere)
P = len(m.cohere_processor.apply_transcription_request(np.zeros(RATE, dtype=np.float32), language="en", transcript_mode="clean")["decoder_input_ids"][0])
g.warm_up((P, P - 1))
m.transcribe(np.zeros(RATE, dtype=np.float32), "en")
print(f"[{SRC}] graphs {len(g.graphs)}, graph warm-up {now() - t0:.1f} s")
mem("after warm-up")
data = items()
ref_path = PRIVATE + "/main_ref.json"
out = {"cold": {}, "passes": {}, "stop": {}}
branch = hasattr(M, "TranscribeSession")
texts = {}
for name, lang, audio, points in data:
    text, _ = m.transcribe_auto(audio, lang)
    texts[f"{name}:{len(audio)}"] = text
    out["cold"][name] = dict(sec=len(audio) / RATE, ms=best(lambda: m.transcribe_auto(audio, lang), 5))
    passes = {}
    if branch:
        session = M.TranscribeSession()
        for end in points + [len(audio)]:
            before = copy.deepcopy(session)
            text, _ = m.transcribe_auto(audio[:end], lang, session=session)
            texts[f"{name}:{end}"] = text

            def one():
                s = copy.deepcopy(before)
                sync(); t = now(); m.transcribe_auto(audio[:end], lang, session=s); sync()
                return (now() - t) * 1000
            passes[str(end)] = dict(ms=min(one() for _ in range(4)), passes=session.passes, ties=session.ties, reused=session.reused, decoded=session.decoded)
    else:
        for end in points + [len(audio)]:
            text, _ = m.transcribe_auto(audio[:end], lang)
            texts[f"{name}:{end}"] = text
            passes[str(end)] = dict(ms=best(lambda: m.transcribe_auto(audio[:end], lang), 4))
    out["passes"][name] = passes
    if points:
        out["stop"][name] = dict(sec=len(audio) / RATE, after=(len(audio) - points[-1]) / RATE, **passes[str(len(audio))])
json.dump(out, open(f"/out/cohere_{SRC}.json", "w"))
if SRC == "main":
    pass
ref = json.load(open(ref_path))
same = sum(texts[k] == ref[k]["text"] for k in texts)
full = [k for k in texts if ref[k].get("full")]
print(f"[{SRC}] text identical to main's reference: clips {sum(texts[k] == ref[k]['text'] for k in full)}/{len(full)}, all passes {same}/{len(texts)}")
for label, rows in (("cold", out["cold"]), ("stop after pause", out["stop"])):
    for grp in GROUPS + ("all",):
        ms = [r["ms"] for r in rows.values() if grp == "all" or group(r["sec"]) == grp]
        if ms:
            print(f"[{SRC}] {label} {grp}: n={len(ms)} median {med(ms):.1f} ms, p90 {pct(ms, .9):.1f} ms, sum {sum(ms):.0f} ms")
if branch:
    stop = out["stop"].values()
    print(f"[{SRC}] stops: decoder passes {sum(r['passes'] for r in stop)}, tie-guard positions {sum(r['ties'] for r in stop)}, chunks used again {sum(r['reused'] for r in stop)}, decoded {sum(r['decoded'] for r in stop)}; eager runs {g.eager_runs}")
mem("end")
