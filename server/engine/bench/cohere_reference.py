"""origin/main: the tokens and text of every clip and pause prefix (private file), and the cold call's time."""
import json
from h import *
from items import items
from operator_server import models as M

m = load_cohere()
from operator_server.cohere_graph import GraphedCohere
g = m.cohere_graph = GraphedCohere(m.cohere)
P = len(m.cohere_processor.apply_transcription_request(np.zeros(RATE, dtype=np.float32), language="en", transcript_mode="clean")["decoder_input_ids"][0])
t = now(); g.warm_up((P, P - 1)); print(f"graph warm-up {now() - t:.1f} s, graphs {len(g.graphs)}")
m.transcribe(np.zeros(RATE, dtype=np.float32), "en")
mem("after warm-up")
rows = []
real = m._generate


def spy(inputs, r, prompts, max_new):
    out = real(inputs, r, prompts, max_new)
    rows.extend(out)
    return out


m._generate = spy
ref = {}
for name, lang, audio, points in items():
    for end in points + [len(audio)]:
        rows.clear()
        text, _ = m.transcribe_auto(audio[:end], lang)
        key = f"{name}:{end}"
        ref[key] = {"tokens": [list(r) for r in rows], "text": text, "seconds": end / RATE, "full": end == len(audio)}
    m._generate = real
    ref[f"{name}:{len(audio)}"]["ms"] = best(lambda: m.transcribe_auto(audio, lang), 5)
    # Automatic language, for the auto path's parity
    m._generate = spy
    rows.clear()
    text, found = m.transcribe_auto(audio, None)
    ref[f"{name}:auto"] = {"tokens": [list(r) for r in rows], "text": text, "language": found}
json.dump(ref, open(PRIVATE + "/main_ref.json", "w"))
full = [v for v in ref.values() if v.get("full")]
print(f"items {len(ref)}: clips {len(full)}, prefixes {sum(1 for k, v in ref.items() if not v.get('full') and not k.endswith(':auto'))}")
for label in GROUPS + ("all",):
    ms = [v["ms"] for v in full if label == "all" or group(v["seconds"]) == label]
    print(f"main cold transcribe {label}: n={len(ms)} median {med(ms):.1f} ms, p90 {pct(ms, 0.9):.1f} ms, sum {sum(ms):.0f} ms")
mem("end")
