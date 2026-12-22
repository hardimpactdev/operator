"""Visible update cadence per phase: bursts of frame changes inside each waveform region.
Usage: python3 cadence.py <run-dir> <tools-dir>
Region per phase from the run's ENVELOPE-MARK frame lines (points x3)."""
import json, re, subprocess, sys, os, statistics

run, tools = sys.argv[1], sys.argv[2]
v0 = float(open(os.path.join(run, "video-start.txt")).read())
marks = open(os.path.join(run, "marks.txt")).read().splitlines()
phases, frames = {}, {}
for line in marks:
    m = re.match(r".*ENVELOPE-MARK ([\d.]+) phase (\w+) (start|end)", line)
    if m: phases.setdefault(m.group(2), {})[m.group(3)] = float(m.group(1))
    m = re.match(r".*ENVELOPE-MARK ([\d.]+) frame (\w+) (.*)", line)
    if m: frames[m.group(2)] = [float(x) for x in re.findall(r"[-\d.]+", m.group(3))]

def roi(name):
    if name == "compact":
        return (330, 60, 160, 75)
    f = frames[name]  # pause x y w h, stop x y w h (points)
    x0 = (f[0] + f[2] + 8) * 3
    x1 = (f[4] - 8) * 3
    return (int(x0), int(f[1] * 3), int(x1 - x0), int(f[3] * 3))

submits = []
for line in open(os.path.join(run, "envelope-check.jsonl")):
    r = json.loads(line)
    if r["kind"] == "submit": submits.append(r["t"])
out = {}
for name, p in phases.items():
    x, y, w, h = roi(name)
    path = os.path.join(run, f"bars-{name}.jsonl")
    if not os.path.exists(path):
        with open(path, "w") as f:
            subprocess.run([os.path.join(tools, "measure-bars"), os.path.join(run, "screen.mov"), str(x), str(y), str(w), str(h)],
                           stdout=f, stderr=subprocess.DEVNULL, check=True)
    a, b = p["start"] - v0 + 1, p["end"] - v0
    prev, changes = None, []
    for line in open(path):
        r = json.loads(line)
        if not a <= r["t"] <= b: continue
        sig = tuple(tuple(v) for v in r["bars"])
        if sig != prev: changes.append(r["t"]); prev = sig
    bursts = []
    for t in changes:
        if not bursts or t - bursts[-1][1] > 0.1: bursts.append([t, t])
        else: bursts[-1][1] = t
    starts = [s for s, _ in bursts]
    gaps = [y - x for x, y in zip(starts, starts[1:])]
    n_sub = len([s for s in submits if a <= s - v0 <= b])
    out[name] = {"roi_px": [x, y, w, h], "seconds": round(b - a, 1), "submits": n_sub,
                 "submit_hz": round(n_sub / (b - a), 2), "visible_updates": len(bursts),
                 "visible_hz": round(len(bursts) / (b - a), 2),
                 "gap_median": round(statistics.median(gaps), 3) if gaps else None,
                 "gap_p95": round(sorted(gaps)[int(0.95 * (len(gaps) - 1))], 3) if gaps else None,
                 "gap_max": round(max(gaps), 3) if gaps else None,
                 "burst_ms_median": round(1000 * statistics.median([e - s for s, e in bursts]), 1) if bursts else None}
print(json.dumps(out, indent=1))
