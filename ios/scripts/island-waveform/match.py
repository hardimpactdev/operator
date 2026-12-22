"""Matches every recorded frame of a waveform region to the submitted snapshot it shows.
Usage: python3 match.py <run-dir> [phase ...]
Needs bars-<phase>.jsonl (from analyze.py or cadence.py) and envelope-check.jsonl. Prints, per phase:
how many snapshots were submitted, how many ever appeared, the delay from submission to first
appearance, and the interval between visible snapshot changes."""
import json, os, re, statistics, sys

run = sys.argv[1]
want = sys.argv[2:]
v0 = float(open(os.path.join(run, "video-start.txt")).read())
phases = {}
for line in open(os.path.join(run, "marks.txt")):
    m = re.match(r".*ENVELOPE-MARK ([\d.]+) phase (\w+) (start|end)", line)
    if m: phases.setdefault(m.group(2), {})[m.group(3)] = float(m.group(1))
subs = [json.loads(l) for l in open(os.path.join(run, "envelope-check.jsonl"))]
subs = [s for s in subs if s["kind"] == "submit" and not s["paused"]]
# Bars, bins per bar, bar width and maximum height (points), as RecordingWidget draws them.
geometry = {"compact": (6, 2, 2.0, 14.0), "lock": (20, 1, 2.5, 29.5), "expanded": (20, 1, 2.5, 29.5)}

def expected(sub, count, size, lo, hi):
    env, newest = sub["envelope"], sub["newestBin"]
    first = newest - len(env) + 1
    group = newest // size
    out = []
    for slot in range(count):
        g = group - (count - 1 - slot)
        vals = [env[b - first] for b in range(g * size, (g + 1) * size) if 0 <= b - first < len(env)]
        out.append(3 * (lo + (hi - lo) * max(vals + [0]) / 100))
    return out

def pct(values, q):
    values = sorted(values)
    return values[int(q * (len(values) - 1))] if values else None

result = {}
for name, p in phases.items():
    if want and name not in want: continue
    count, size, lo, hi = geometry[name]
    a, b = p["start"] + 1, p["end"]
    cand = [s for s in subs if a - 6 <= s["t"] <= b]
    profiles = [(s, expected(s, count, size, lo, hi)) for s in cand]
    matched = []  # (uptime, submit index in cand, error per bar)
    for line in open(os.path.join(run, f"bars-{name}.jsonl")):
        r = json.loads(line)
        t = r["t"] + v0
        if not a <= t <= b or len(r["bars"]) != count: continue
        heights = [h for _, h in r["bars"]]
        best = None
        for i, (s, e) in enumerate(profiles):
            if s["t"] > t + 0.02 or s["t"] < t - 6: continue
            err = sum(abs(x - y) for x, y in zip(heights, e)) / count
            if best is None or err < best[1]: best = (i, err)
        if best: matched.append((t, best[0], best[1]))
    good = [m for m in matched if m[2] <= 4.0]  # within ~1.3 pt per bar on average
    first = {}
    for t, i, _ in good:
        first.setdefault(i, t)
    delays = [first[i] - profiles[i][0]["t"] for i in first]
    in_window = [i for i, (s, _) in enumerate(profiles) if a <= s["t"] <= b - 1]
    shown = [i for i in in_window if i in first]
    changes, prev = [], None
    for t, i, _ in good:
        if i != prev: changes.append(t); prev = i
    gaps = [y - x for x, y in zip(changes, changes[1:])]
    result[name] = {
        "frames_measured": len(matched), "frames_matched": len(good),
        "median_error_px": round(statistics.median([m[2] for m in matched]), 2) if matched else None,
        "submitted": len(in_window), "ever_shown": len(shown),
        "shown_fraction": round(len(shown) / len(in_window), 3) if in_window else None,
        "delay_median_s": round(statistics.median(delays), 3) if delays else None,
        "delay_p95_s": round(pct(delays, 0.95), 3) if delays else None,
        "visible_change_interval_median_s": round(statistics.median(gaps), 3) if gaps else None,
        "visible_change_interval_p95_s": round(pct(gaps, 0.95), 3) if gaps else None,
        "visible_change_interval_max_s": round(max(gaps), 3) if gaps else None,
    }
print(json.dumps(result, indent=1))
