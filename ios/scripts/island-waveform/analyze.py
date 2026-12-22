"""Correlates the recorded Live Activity frames with the scripted envelope.
Usage: python3 scripts/island-waveform/analyze.py <run-dir> <tools-dir with compiled measure-bars>
Run dir from scripts/test-island-waveform-vm.sh. Writes analysis.json and prints a summary.

Clock: frame uptime = video-start + pts, then corrected by the system timer. The harness logs
wall clock and uptime when it starts the activity (timer origin = that wall clock - 15 s), so the
timer's digits flip at whole seconds after that uptime. The median residual of the observed
flips is subtracted; latencies are therefore relative to the system's own timer rendering."""
import json, os, re, statistics, subprocess, sys

run, tools = sys.argv[1], sys.argv[2]
v0 = float(open(os.path.join(run, "video-start.txt")).read())
log = [json.loads(l) for l in open(os.path.join(run, "envelope-check.jsonl"))]
script = next(r for r in log if r["kind"] == "script")
clock = next((r for r in log if r["kind"] == "clock"), None)
submits = [r for r in log if r["kind"] == "submit"]
completes = [r["t"] for r in log if r["kind"] == "complete"]
signals = [r for r in log if r["kind"] == "signal"]
mode = script["mode"]
t0, cycle = script["t"], script["cycle"]
events = script["events"]

phases, frames = {}, {}
for line in open(os.path.join(run, "marks.txt")):
    m = re.match(r".*ENVELOPE-MARK ([\d.]+) phase (\w+) (start|end)", line)
    if m: phases.setdefault(m.group(2), {})[m.group(3)] = float(m.group(1))
    m = re.match(r".*ENVELOPE-MARK ([\d.]+) frame (\w+) (.*)", line)
    if m and m.group(2) not in frames: frames[m.group(2)] = [float(x) for x in re.findall(r"[-\d.]+", m.group(3))]

# Five bars in the Operator mark's proportions (RecordingWidget OperatorBars): centre-bar height (pt).
RATIOS = [250.568 / 566.864, 422.1185 / 566.864, 1.0, 422.1185 / 566.864, 250.568 / 566.864]
geometry = {"compact": (5, 14.0), "lock": (5, 32.0), "expanded": (5, 32.0)}

def roi(name):
    if name == "compact": return (330, 60, 160, 75)
    if name == "timer":
        f = frames["compact"]
        return (int(f[0] * 3), int(f[1] * 3), int(f[2] * 3), int(f[3] * 3))
    f = frames[name]
    x0, x1 = (f[0] + f[2] + 8) * 3, (f[4] - 8) * 3
    return (int(x0), int(f[1] * 3), int(x1 - x0), int(f[3] * 3))

def measured(name):
    path = os.path.join(run, f"bars-{name}.jsonl")
    if not os.path.exists(path):
        x, y, w, h = roi(name)
        with open(path, "w") as f:
            subprocess.run([os.path.join(tools, "measure-bars"), os.path.join(run, "screen.mov"),
                            str(x), str(y), str(w), str(h)], stdout=f, stderr=subprocess.DEVNULL, check=True)
    return [json.loads(l) for l in open(path)]

def pct(v, q):
    v = sorted(v)
    return round(v[int(round(q * (len(v) - 1)))], 3) if v else None

def summary(v):
    return {"n": len(v), "median": pct(v, 0.5), "p95": pct(v, 0.95), "max": round(max(v), 3) if v else None}

# Clock correction from the compact timer (only before any pause: a resume moves the origin).
offset, flips = 0.0, []
if clock and "compact" in phases:
    a = phases["compact"]["start"] + 0.5
    b = phases["compact"]["end"]
    first_signal = min([s["t"] for s in signals] + [float("inf")])
    prev = None
    for r in measured("timer"):
        t = v0 + r["t"]
        if not a <= t <= min(b, first_signal): continue
        sig = r["bars"]
        if prev is not None and sig != prev:
            residual = (t - clock["t"]) % 1.0
            if residual > 0.5: residual -= 1.0
            flips.append(residual)
        prev = sig
    # Several frames change around one flip (anti-aliasing); keep the first change per second.
    if flips: offset = statistics.median(flips)

def frame_time(r): return v0 + r["t"] - offset

def norm_profile(r, name):
    count, height = geometry[name]
    hs = [h for _, h in r["bars"]]
    if len(hs) != count: return None
    w = 3 * height * 54 / 566.864
    return [max(0.0, min(1.0, (h - w) / (RATIOS[i] * (3 * height - w)))) for i, h in enumerate(hs)]

def bumps(p):
    n, inside, low_since = 0, False, True
    for v in p:
        if v >= 0.35:
            if not inside and low_since: n += 1
            inside, low_since = True, False
        elif v <= 0.15:
            inside, low_since = False, True
    return n

result = {"run": os.path.basename(run), "mode": mode, "clock_offset_s": round(offset, 3),
          "timer_flips_used": len(flips), "publish_interval": script.get("interval")}
# Publication cadence from the app log.
st = [s["t"] for s in submits if not s["paused"]]
gaps = [y - x for x, y in zip(st, st[1:])]
busy = [g for g in gaps if g < 1.5]
result["submissions"] = {"count": len(st), "completed": len(completes),
                         "interval_while_publishing": summary(busy)}
cg = [y - x for x, y in zip(completes, completes[1:])]
result["completion_gap_while_publishing"] = summary([g for g in cg if g < 1.5])
duration = (max(st) - min(st)) if st else 0
result["recording_seconds_logged"] = round(duration, 1)

for name, p in phases.items():
    if name not in geometry: continue
    a, b = p["start"] + 1, p["end"]
    rows = []
    for r in measured(name):
        t = frame_time(r)
        if a <= t <= b:
            prof = norm_profile(r, name)
            if prof: rows.append((t, prof))
    info = {"seconds": round(b - a, 1), "frames": len(rows), "roi_px": roi(name)}
    # Visible changes (any bar moved by more than 1 px equivalent).
    changes, prev = [], None
    for t, prof in rows:
        if prev is None or max(abs(x - y) for x, y in zip(prof, prev)) > 0.04:
            changes.append(t)
        prev = prof
    bursts = []
    for t in changes:
        if not bursts or t - bursts[-1][1] > 0.15: bursts.append([t, t])
        else: bursts[-1][1] = t
    info["visible_updates"] = len(bursts)
    vg = [y[0] - x[0] for x, y in zip(bursts, bursts[1:])]
    info["visible_update_gap"] = summary(vg)
    if mode in ("script", "stale"):
        newest = [(t, prof[2]) for t, prof in rows]
        onsets, offsets, missed_on, missed_off = [], [], [], []
        late = {"onset": [], "offset": []}
        bump_ok, bump_total = 0, 0
        stop_at = t0 + 16.3 if mode == "stale" else float("inf")
        k = 0
        while t0 + k * cycle < b:
            base = t0 + k * cycle
            for i, e in enumerate(events):
                on, off = base + e["start"], base + e["end"]
                if on >= stop_at: continue
                before = e["start"] - events[i - 1]["end"] if i > 0 else e["start"] + cycle - events[-1]["end"]
                after_gap = events[i + 1]["start"] - e["end"] if i + 1 < len(events) else cycle - e["end"] + events[0]["start"]
                # Onset: the newest bars rise (a rising edge, not bars still up from earlier speech).
                if before >= 0.5 and a <= on and on + 2 <= b:
                    hit, last = None, None
                    for t, v in newest:
                        if t < on - 0.2: continue
                        if t > on + 2: break
                        if t >= on and v >= 0.35 and last is not None and last < 0.35: hit = t; break
                        last = v
                    (onsets if hit else missed_on).append(round(hit - on, 3) if hit else on)
                    if hit and on - t0 >= 180: late["onset"].append(hit - on)
                # Offset: the newest bars fall to the floor.
                if after_gap >= 0.5 and a <= off and off + 2 <= b and off < stop_at:
                    hit, last = None, None
                    for t, v in newest:
                        if t < off - 0.2: continue
                        if t > off + 2: break
                        if t >= off and v <= 0.15 and last is not None and last > 0.15: hit = t; break
                        last = v
                    (offsets if hit else missed_off).append(round(hit - off, 3) if hit else off)
                    if hit and off - t0 >= 180: late["offset"].append(hit - off)
            # Words 2 and 3 (250 ms apart) must stay separate bumps.
            w0, w1 = base + 3.4, base + 4.6
            if a <= w0 and w1 <= b and w1 < stop_at:
                bump_total += 1
                need = 2 if name == "compact" else 3
                if max([bumps(prof) for t, prof in rows if w0 <= t <= w1] + [0]) >= need: bump_ok += 1
            k += 1
        info["onset_latency"] = summary(onsets)
        info["onset_missed"] = len(missed_on)
        info["offset_latency"] = summary(offsets)
        info["offset_missed"] = len(missed_off)
        info["after_3_min"] = {"onset": summary(late["onset"]), "offset": summary(late["offset"])}
        info["two_words_separate"] = f"{bump_ok}/{bump_total}"
        if mode == "stale":
            after = [(t, v) for t, v in newest if t >= stop_at]
            floor = next((t for t, v in after if v <= 0.15), None)
            info["stale_floor_after_stop_s"] = round(floor - stop_at, 3) if floor else None
            info["stale_max_newest_after_1s"] = round(max([v for t, v in after if t >= stop_at + 1] + [0]), 3)
    if mode == "constant":
        settled = [prof for t, prof in rows if t >= max(a, t0 + 4)]
        if settled:
            ref = settled[0]
            info["constant_max_bar_change"] = round(max(max(abs(x - y) for x, y in zip(p, ref)) for p in settled), 3)
            info["constant_bar_values"] = [round(v, 2) for v in ref]
        info["constant_submits_after_fill"] = len([s for s in submits if a <= s["t"] <= b and s["t"] >= t0 + 4])
    result[name] = info

json.dump(result, open(os.path.join(run, "analysis.json"), "w"), indent=1)
print(json.dumps(result, indent=1))
