#!/usr/bin/env python3
"""Summarize ScreenCaptureKit display timestamps around timed panel switches.

Usage: python3 scripts/summarize-panel-frames.py <appearance>-switches.json
The adjacent .log supplies model-switch uptime. Reports changed-frame intervals
inside the first 250 ms of each switch, excluding idle gaps between switches.
This measures captured compositor cadence, not CPU duration or GPU render cost.
"""
import json
import math
from pathlib import Path
import re
import statistics
import sys


def stats(values):
    if not values:
        return None
    values = sorted(values)
    return dict(count=len(values), median_ms=round(statistics.median(values), 3),
                p95_ms=round(values[math.ceil(len(values) * .95) - 1], 3),
                max_ms=round(values[-1], 3), over_16_7_ms=sum(x > 16.7 for x in values),
                over_20_ms=sum(x > 20 for x in values))


def main(path):
    data = json.loads(path.read_text())
    if data.get("stream_error"):
        raise SystemExit(f"Incomplete capture: {data['stream_error']}")
    log = path.with_suffix(".log").read_text()
    switches = [float(x) for x in re.findall(r"PANEL_PROFILE_SWITCH \d+ \w+ uptime=([\d.]+)", log)]
    if len(switches) != 24 or "PANEL_PROFILE_END" not in log:
        raise SystemExit("Not a complete 24-switch run")
    # A repeated image is not evidence of another animation frame.
    changed = []
    for frame in sorted(data["frames"], key=lambda f: f["uptime"]):
        if not changed or (frame["hash"] != changed[-1]["hash"] and frame["uptime"] > changed[-1]["uptime"]):
            changed.append(frame)
    if not changed or data["frames"][0]["uptime"] > switches[0] or data["frames"][-1]["uptime"] < switches[-1] + .16:
        raise SystemExit("Capture does not cover all switches")
    rows, intervals, responses = [], [], []
    for index, start in enumerate(switches):
        times = [f["uptime"] for f in changed if start <= f["uptime"] <= start + .25]
        if len(times) < 2:
            raise SystemExit(f"Switch {index}: fewer than two changed frames; no animation cadence is available")
        gaps = [(b - a) * 1000 for a, b in zip(times, times[1:])]
        response = (times[0] - start) * 1000 if times else None
        rows.append(dict(switch=index, changed_frames=len(times), first_changed_frame_ms=response,
                         intervals=stats(gaps)))
        intervals.extend(gaps)
        if response is not None:
            responses.append(response)
    print(json.dumps(dict(source=str(path), window_ms=250, complete_frames=len(data["frames"]),
                          changed_frames=len(changed), intervals=stats(intervals),
                          first_changed_frame=stats(responses), switches=rows), indent=2))


if __name__ == "__main__":
    main(Path(sys.argv[1]))
