"""Branch against main on every 1 s prefix: cold, and as one stream with a pass per second (each pass drafted by
the one before). Then the verify pass against the step graphs position by position (the tie guard's calibration)."""
import json, sys
from h import *
from items import items, grid
from operator_server import models as M, cohere_features as CF
from operator_server.cohere_graph import GraphedCohere, TOKEN_SLOTS, VERIFY_TOKENS, EOS

RUN = set(sys.argv[1:]) or {"cold", "stream", "calibrate"}
m = load_cohere()
g = m.cohere_graph = GraphedCohere(m.cohere)
P = len(m.cohere_prompt("en", "clean"))
g.warm_up((P, P - 1))
m.transcribe(np.zeros(RATE, dtype=np.float32), "en")
ref = json.load(open(PRIVATE + "/main_ref_grid.json"))
full = json.load(open(PRIVATE + "/main_ref.json"))
data = items()
got = []
real = m._chunk


def spy(audio, span, prompt, limit, mode, session, last):
    tokens = real(audio, span, prompt, limit, mode, session, last)
    got.append(list(prompt) + list(tokens))
    return tokens


m._chunk = spy
if "cold" in RUN:
    same = n = 0
    bad = []
    for name, lang, audio, _ in data:
        for end in grid(audio):
            got.clear()
            text, _ = m.transcribe_auto(audio[:end], lang)
            r = ref[f"{name}:{end}"]
            ok = got == r["tokens"] and text == r["text"]
            same += ok; n += 1
            if not ok:
                bad.append(f"{name}:{end}")
    print(f"cold, every 1 s prefix: token-identical to main {same}/{n}; not identical: {bad}", flush=True)
if "stream" in RUN:
    for gap in (0.5, 0.0):
        g.tie_gap = gap
        same = n = ties = replayed = passes = decoded = reused = corrected = 0
        bad = []
        g.corrected = 0
        for name, lang, audio, _ in data:
            session = M.TranscribeSession()
            for end in grid(audio) + [len(audio)]:
                got.clear()
                text, _ = m.transcribe_auto(audio[:end], lang, session=session)
                r = ref.get(f"{name}:{end}") or full[f"{name}:{end}"]
                ok = text == r["text"] and all(row in r["tokens"] for row in got)
                same += ok; n += 1
                ties += session.ties; passes += session.passes; decoded += session.decoded; reused += session.reused
                if not ok:
                    bad.append(f"{name}:{end}")
        print(f"stream with a pass every 1 s, tie gap {gap}: identical to main's cold pass {same}/{n}; chunks decoded {decoded}, used again {reused}, "
              f"decoder passes {passes}, tie-guard positions {ties}, verified tokens the step graphs changed {g.corrected}, eager runs {g.eager_runs}; not identical: {bad}", flush=True)
    g.tie_gap = 0.5
if "calibrate" in RUN:
    # One verify pass over a chunk's whole serial transcript, against the step graphs' own choices and gaps.
    m._chunk = real
    fe = m.cohere_processor.feature_extractor
    positions = flips = 0
    dev = []
    flip_rows = []
    for name, lang, audio, points in data:
        prompt = m.cohere_prompt(lang, "clean")
        for end in sorted(set(points + grid(audio, 2.0) + [len(audio)])):
            clip = audio[:end]
            max_new = min(int(12 * min(len(clip) / RATE, 35) + 24), g.max_tokens - P - 1)
            for start, stop in CF.chunk_spans(clip, fe):
                features, mask = m._features(clip[start:stop], "clean")
                slots = g.encode(features, mask)
                tokens = g._steps(slots, prompt, max_new)
                n = len(tokens) + (1 if len(tokens) < max_new else 0)
                serial = g.tokens[P:P + n].tolist()
                serial_gaps = g.gaps[P:P + n].tolist()
                window = prompt + tokens
                size = next(v for v in VERIFY_TOKENS if v >= len(window))
                g.tokens[:size].copy_(torch.tensor(window + [0] * (size - len(window))))
                g.position.zero_()
                g._replay(("verify", size, next(s for s in TOKEN_SLOTS if s >= size), g.max_frames))
                choice = g.choices[P:P + n].tolist()
                gaps = g.gaps[P:P + n].tolist()
                for a, b, x, y in zip(serial, choice, serial_gaps, gaps):
                    positions += 1
                    dev.append(abs(x - y))
                    if a != b:
                        flips += 1
                        flip_rows.append((round(x, 3), round(y, 3)))
    d = np.array(dev)
    print(f"verify pass against the step graphs: {positions} positions; greedy token differs at {flips}; (step gap, verify gap) there: {flip_rows}")
    print(f"  |verify gap - step gap|: max {d.max():.3f}; == 0: {(d == 0).mean() * 100:.1f} %; <= 0.125: {(d <= 0.125).mean() * 100:.2f} %; > 0.25: {(d > 0.25).sum()}; > 0.375: {(d > 0.375).sum()}; >= 0.5: {(d >= 0.5).sum()}")
mem("end")
