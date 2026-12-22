"""origin/main: the tokens and text of every 1 s prefix of every clip (private file)."""
import json
from h import *
from items import items, grid

m = load_cohere()
from operator_server.cohere_graph import GraphedCohere
g = m.cohere_graph = GraphedCohere(m.cohere)
P = len(m.cohere_processor.apply_transcription_request(np.zeros(RATE, dtype=np.float32), language="en", transcript_mode="clean")["decoder_input_ids"][0])
g.warm_up((P, P - 1))
rows = []
real = m._generate


def spy(inputs, r, prompts, max_new):
    out = real(inputs, r, prompts, max_new)
    rows.extend(out)
    return out


m._generate = spy
ref = {}
t = now()
for name, lang, audio, _ in items():
    for end in grid(audio):
        rows.clear()
        text, _ = m.transcribe_auto(audio[:end], lang)
        ref[f"{name}:{end}"] = {"tokens": [list(r) for r in rows], "text": text}
json.dump(ref, open(PRIVATE + "/main_ref_grid.json", "w"))
print(f"main: {len(ref)} one-second prefixes in {now() - t:.0f} s")
