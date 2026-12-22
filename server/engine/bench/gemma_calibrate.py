"""The Gemma close-call guard's calibration: every rewrite call of the corpora on the older passes (main's) and on
the one-pass path without a guard; where the tokens differ, the one-pass gap there; and what each threshold costs."""
import json, os, sys
os.environ["OPERATOR_SERVER_SPEECH"] = "off"
from h import *
from operator_server import models as M, mobile_cleanup as MC, mobile_layout as ML
import layout_eval as LE

DICTIONARY = ["Operator", "Orbit", "Conn", "Hauzer", "Mealou", "Incus", "Vite", "Cohere", "Gemma", "Recall"]
models = M.Models(); models.warm_up()
dec = models.decider(None); graph = dec.graph
calls = []
real = dec.rewrite
kind = {"now": "?"}


def spy(digest, ids, limit, stop, drafts=None, width=None):
    calls.append((kind["now"], digest, list(ids), limit, list(stop), drafts, width))
    return real(digest, ids, limit, stop, drafts, width)


dec.rewrite = spy
M.GEMMA_TAIL = False  # the pipeline follows main's tokens
ref = json.load(open(PRIVATE + "/main_ref.json"))
settings = MC.Settings(DICTIONARY)
for key, row in ref.items():
    if row.get("full"):
        lang = "nl" if key.startswith("nl") else "en"
        kind["now"] = "clip cleanup"; cleaned = MC.clean(models, row["text"], lang, settings)
        kind["now"] = "clip message"; ML.lay(models, cleaned, lang, style="message")
        kind["now"] = "clip note"; ML.lay(models, cleaned, lang, style="note")
for line in open("/repo/server/engine/parity/corpus.jsonl"):
    case = json.loads(line)
    kind["now"] = "corpus cleanup"
    MC.clean(models, case["text"], case["language"], MC.Settings(case.get("dictionary") or [], profanity=bool(case.get("profanityFilter"))))
for case in LE.CASES:
    for style in ("message", "note"):
        kind["now"] = "eval " + style
        ML.lay(models, case["text"], case["language"], style=style)
dec.rewrite = real
print(f"{len(calls)} rewrite calls")
rows = []
for k, digest, ids, limit, stop, drafts, width in calls:
    if digest not in dec.prefixes:
        continue
    M.GEMMA_TAIL = False
    want = real(digest, ids, limit, stop, drafts, width)
    t_old = best(lambda: real(digest, ids, limit, stop, drafts, width), 2)
    M.GEMMA_TAIL = True; M.GEMMA_TIE_GAP = 0.0
    dec.trace = []
    got = real(digest, ids, limit, stop, drafts, width)
    trace = dec.trace; dec.trace = None
    t_new = best(lambda: real(digest, ids, limit, stop, drafts, width), 2)
    tokens = [t for c, g in trace for t in c]
    gaps = [x for c, g in trace for x in g]
    flip = None
    if got != want:
        at = next((i for i, (a, b) in enumerate(zip(got, want)) if a != b), min(len(got), len(want)))
        flip = gaps[at] if at < len(gaps) else None
    rows.append(dict(kind=k, same=got == want, flip=flip, min_gap=min(gaps), n=len(gaps), old=t_old, new=t_new, gaps=gaps))
print(f"calls measured {len(rows)}; one-pass tokens equal to the older passes' without a guard: {sum(r['same'] for r in rows)}/{len(rows)}")
print("  the one-pass gap at the first token that differs:", sorted(r["flip"] for r in rows if not r["same"]))
allg = np.array([x for r in rows for x in r["gaps"]])
print(f"  tokens {allg.size}: gap < 0.125: {(allg < 0.125).mean() * 100:.2f} %, < 0.25: {(allg < 0.25).mean() * 100:.2f} %, < 0.375: {(allg < 0.375).mean() * 100:.2f} %, < 0.5: {(allg < 0.5).mean() * 100:.2f} %, < 1: {(allg < 1).mean() * 100:.2f} %")
for k in sorted({r["kind"] for r in rows}) + ["all"]:
    rs = [r for r in rows if k == "all" or r["kind"] == k]
    old = sum(r["old"] for r in rs)
    line = f"  {k}: {len(rs)} calls, older passes {old:.0f} ms, one pass without guard {sum(r['new'] for r in rs):.0f} ms"
    for tau in (0.25, 0.5, 0.75, 1.0):
        cost = sum(r["new"] + (r["old"] if r["min_gap"] < tau else 0) for r in rs)
        line += f" | guard {tau}: {sum(r['min_gap'] < tau for r in rs)} close, <= {cost:.0f} ms ({old / cost:.2f}x)"
    print(line)
json.dump([{k: v for k, v in r.items() if k != "gaps"} for r in rows], open("/out/gemma_cal.json", "w"))
mem("end")
