"""Gemma cleanup and layout on main or the branch: outputs (private file), time, passes. On the branch, parity
against main's file. usage: gemma.py <tag> [clips] [corpus] [layout] [decide] [soak]   env OPV_GEMMA: k=v,..."""
import json, os, sys
os.environ["OPERATOR_SERVER_SPEECH"] = "off"
from h import *
from operator_server import models as M, mobile_cleanup as MC, mobile_layout as ML, cleanup_text as CT
import layout_eval as LE

TAG = sys.argv[1]
RUN = set(sys.argv[2:]) or {"clips", "corpus", "layout", "decide"}
for pair in filter(None, os.environ.get("OPV_GEMMA", "").split(",")):
    k, v = pair.split("=")
    setattr(M, k, type(getattr(M, k))(float(v)) if not isinstance(getattr(M, k), bool) else v == "1")
    print("set", k, getattr(M, k))
if os.environ.get("OPV_NOTE_WIDTH"):
    ML.DRAFT_WIDTH["note"] = int(os.environ["OPV_NOTE_WIDTH"])
    print("note layout draft width", ML.DRAFT_WIDTH["note"])
DICTIONARY = ["Operator", "Orbit", "Conn", "Hauzer", "Mealou", "Incus", "Vite", "Cohere", "Gemma", "Recall"]
t0 = now()
models = M.Models()
t1 = now()
models.warm_up()
print(f"[{SRC}] load {t1 - t0:.1f} s, warm-up {now() - t1:.1f} s")
mem("after warm-up")
dec = models.decider(None)
graph = dec.graph
print("graphs", len(graph.graphs))
eager = {"n": 0}
if not hasattr(graph, "eager_runs"):
    orig = graph._run_into
    def counted(mode, T, n):
        eager["n"] += 1
        return orig(mode, T, n)
    # main: _replay calls _run_into only without a graph; capture is over by now
    graph._run_into = counted


def eager_runs():
    return getattr(graph, "eager_runs", eager["n"])


def timed(fn, n=3):
    fn()
    before = graph.replays
    out = fn()
    passes = graph.replays - before
    return out, best(fn, n), passes


out = {}
if "clips" in RUN:
    ref = json.load(open(PRIVATE + "/main_ref.json"))
    settings = MC.Settings(DICTIONARY)
    for key, row in ref.items():
        if not row.get("full"):
            continue
        name = key.split(":")[0]
        lang = "nl" if name.startswith("nl") else "en"
        text = row["text"]
        cleaned, tc, pc = timed(lambda: MC.clean(models, text, lang, settings))
        message, tm, pm = timed(lambda: ML.lay(models, cleaned, lang, style="message"))
        note, tn, pn = timed(lambda: ML.lay(models, cleaned, lang, style="note"))
        out["clip:" + name] = dict(sec=row["seconds"], cleaned=cleaned, message=message, note=note, final=MC.finish(message, True, lang, settings),
                                   t=dict(cleanup=tc, message=tm, note=tn), p=dict(cleanup=pc, message=pm, note=pn))
if "corpus" in RUN:
    for line in open("/repo/server/engine/parity/corpus.jsonl"):
        case = json.loads(line)
        settings = MC.Settings(case.get("dictionary") or [], profanity=bool(case.get("profanityFilter")))
        cleaned, tc, pc = timed(lambda: MC.clean(models, case["text"], case["language"], settings), 2)
        out["corpus:" + case["id"]] = dict(cleaned=cleaned, t=dict(cleanup=tc), p=dict(cleanup=pc))
if "layout" in RUN:
    for case in LE.CASES:
        row = dict(kind=case["kind"], t={}, p={})
        for style in ("message", "note"):
            laid, t, p = timed(lambda: ML.lay(models, case["text"], case["language"], style=style), 2)
            row[style] = laid; row["t"][style] = t; row["p"][style] = p
            got, want = LE.normal(laid), LE.normal(case["expected"])
            row[style + "_exact"] = got == want
            row[style + "_items"] = LE.items(laid) == LE.items(case["expected"]) if case["kind"] == "list" else None
            row[style + "_false_list"] = bool(LE.items(laid)) if case["kind"] == "plain" else None
        out["layout:" + case["id"]] = row
if "decide" in RUN:
    q = MC.Qwen(dec)
    digits = [q.special[str(d)] for d in range(10)]
    digest = dec.add_prefix(q.decision_prefix())
    for i, (app, text, items, answers, notes, *before) in enumerate(CT.DECISION_EXAMPLES):
        ids = q.encode(CT.decision_user(text, items, app, notes, before[0] if before else "")) + q.assistant()
        forced = [{"forced": q.encode(CT.answer_prefix(j)), "allowed": digits[:min(len(item[2]), 9) + 1]} for j, item in enumerate(items)]
        (choices, probabilities), t, p = timed(lambda: dec.decide(digest, ids, forced, CT.THRESHOLD), 3)
        out[f"decide:{i}"] = dict(choices=choices, probabilities=probabilities, answers=list(answers), t=dict(decide=t), p=dict(decide=p))
json.dump(out, open(f"{PRIVATE}/gemma_{SRC}_{TAG}.json", "w"))
mem("after runs")
print(f"eager runs {eager_runs()}; tail calls {getattr(dec, 'tail_calls', 0)}, close calls {getattr(dec, 'close_calls', 0)}, whole calls on the older passes {getattr(dec, 'older_calls', 0)}; graphs {len(graph.graphs)}")


def summarize(rows, label, keys):
    for k in keys:
        ts = [r["t"][k] for r in rows if k in r["t"]]
        ps = [r["p"][k] for r in rows if k in r["p"]]
        if ts:
            print(f"  {label} {k}: n={len(ts)} total {sum(ts):.0f} ms, median {med(ts):.1f}, p90 {pct(ts, .9):.1f} ms; passes {sum(ps)}")


for prefix, keys in (("clip", ("cleanup", "message", "note")), ("corpus", ("cleanup",)), ("layout", ("message", "note")), ("decide", ("decide",))):
    rows = [v for k, v in out.items() if k.startswith(prefix + ":")]
    if rows:
        summarize(rows, prefix, keys)
        if prefix == "clip":
            for grp in GROUPS:
                rs = [r for r in rows if group(r["sec"]) == grp]
                tot = [r["t"]["cleanup"] + r["t"]["message"] for r in rs]
                print(f"    clips {grp}: n={len(rs)} cleanup + message layout median {med(tot):.1f}, p90 {pct(tot, .9):.1f}, sum {sum(tot):.0f} ms")
        if prefix == "layout":
            for style in ("message", "note"):
                lists = [r for r in rows if r["kind"] == "list"]; plain = [r for r in rows if r["kind"] == "plain"]
                print(f"  layout_eval {style}: exact {sum(r[style + '_exact'] for r in rows)}/{len(rows)}, list exact {sum(r[style + '_exact'] for r in lists)}/{len(lists)}, "
                      f"list items {sum(r[style + '_items'] for r in lists)}/{len(lists)}, plain kept {sum(r[style + '_exact'] for r in plain)}/{len(plain)}, false lists {sum(r[style + '_false_list'] for r in plain)}/{len(plain)}")
        if prefix == "decide":
            print(f"  decisions matching the prompt's example answers: {sum(r['choices'] == r['answers'] for r in rows)}/{len(rows)}")

base_path = f"{PRIVATE}/gemma_main_base.json"  # main's run with the tag "base"
if SRC != "main" and os.path.exists(base_path):
    base = json.load(open(base_path))
    for prefix, fields in (("clip", ("cleaned", "message", "note", "final")), ("corpus", ("cleaned",)), ("layout", ("message", "note")), ("decide", ("choices",))):
        keys = [k for k in out if k.startswith(prefix + ":") and k in base]
        if not keys:
            continue
        for f in fields:
            same = [k for k in keys if out[k][f] == base[k][f]]
            print(f"  PARITY {prefix} {f}: identical to main {len(same)}/{len(keys)}; not: {[k for k in keys if k not in same][:12]}")
        if prefix == "decide":
            d = [abs(a - b) for k in keys for pa, pb in zip(out[k]["probabilities"], base[k]["probabilities"]) for a, b in zip(pa, pb)]
            exact = sum(out[k]["probabilities"] == base[k]["probabilities"] for k in keys)
            print(f"  PARITY decide probabilities: bit-identical lists {exact}/{len(keys)}; max |difference| {max(d):.6f} over {len(d)} probabilities")
        for f in out[keys[0]]["t"]:
            a = sum(base[k]["t"][f] for k in keys); b = sum(out[k]["t"][f] for k in keys)
            pa = sum(base[k]["p"][f] for k in keys); pb = sum(out[k]["p"][f] for k in keys)
            print(f"  SPEED {prefix} {f}: main {a:.0f} ms / {pa} passes -> {b:.0f} ms / {pb} passes ({a / b:.2f}x)")

if "soak" in RUN:
    ref = json.load(open(PRIVATE + "/main_ref.json"))
    texts = [(k.split(":")[0], v["text"]) for k, v in ref.items() if v.get("full")]
    settings = MC.Settings(DICTIONARY)
    first = {}
    torch.cuda.reset_peak_memory_stats()
    start_reserved, start_graphs, start_eager = torch.cuda.memory_reserved(), len(graph.graphs), eager_runs()
    rounds = int(os.environ.get("OPV_SOAK", "12"))
    same = total = 0
    t = now()
    for r in range(rounds):
        for name, text in texts:
            lang = "nl" if name.startswith("nl") else "en"
            cleaned = MC.clean(models, text, lang, settings)
            got = (cleaned, ML.lay(models, cleaned, lang, style="message"), ML.lay(models, cleaned, lang, style="note"))
            first.setdefault(name, got)
            same += got == first[name]; total += 1
    print(f"soak: {rounds} rounds of cleanup, message layout, note layout over {len(texts)} clips in {now() - t:.0f} s: outputs equal to the first round {same}/{total}; "
          f"reserved {start_reserved / 2**30:.2f} -> {torch.cuda.memory_reserved() / 2**30:.2f} GiB (peak {torch.cuda.max_memory_reserved() / 2**30:.2f}); "
          f"graphs {start_graphs} -> {len(graph.graphs)}; eager runs {eager_runs() - start_eager}")
