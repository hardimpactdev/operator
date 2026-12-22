#!/usr/bin/env python3
"""The Operator keyboard's key rows in every frame of a screen recording (dark appearance).

Usage: keyboard-open-frames.py <recording.mp4> [--openings N]

ffmpeg scales each frame to 2 pixels per point (880 wide for a 440 pt phone) and writes it as raw
grey; no imaging libraries are needed. Key fills are brighter than the dark keyboard sheet, so
every pixel row of the lower half is counted for key pixels; runs of busy rows are key rows. For
each row the frame's time, its top and bottom, and the left and right edge of its keys (along the
row's middle) are printed in points, whenever a frame differs from the one before. A keyboard that
opens as one layout shows four rows of 48 pt at once, in their final place; one that reflows shows
a row missing, short or moving between frames.

It then judges every frame with the keyboard's sheet on screen, in every opening, the first one
too. The rows' place in the sheet is the layout the recording shows most often with four rows. A
row that should be on screen (the sheet slides in from below) must be there, at that place in the
sheet, within 2 pt; a row elsewhere is wrong too. Rows cut by the screen's bottom edge are not
judged. Exits 1 when a frame is wrong, when there is no four-row layout, or when fewer than
`--openings` openings were recorded. Only frames with no sheet below the screen's middle (the app
launching) are left out. Which keyboard is up is never read from the rows being judged: the
recording must show only Operator's keyboard (test-keyboard-open.sh makes it the first keyboard),
and a frame of another keyboard, or of the system's keyboard menu, is wrong.
"""
import collections
import json
import subprocess
import sys

video = sys.argv[1]
want_openings = int(sys.argv[sys.argv.index("--openings") + 1]) if "--openings" in sys.argv else 1
probe = json.loads(subprocess.run(
    ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
     "-show_entries", "frame=best_effort_timestamp_time", "-of", "json", video],
    check=True, capture_output=True, text=True).stdout)
src_w, src_h = probe["streams"][0]["width"], probe["streams"][0]["height"]
points = src_w / 3  # simulator recordings are at 3x
PX = 2              # pixels per point after scaling
width = int(points * PX)
height = int(src_h / src_w * width) // 2 * 2
times = [float(f["best_effort_timestamp_time"]) for f in probe["frames"]]
raw = subprocess.run(["ffmpeg", "-v", "error", "-i", video, "-fps_mode", "passthrough", "-vf", f"scale={width}:{height}",
                      "-f", "rawvideo", "-pix_fmt", "gray", "-"], check=True, capture_output=True).stdout
size = width * height
KEY = 52  # dark key fill is 61-68 grey, letters brighter; the sheet is about 30, the app black
binary = bytes(1 if v >= KEY else 0 for v in range(256))
SHEET = 18  # the keyboard's sheet (about 30 grey) against the probe app's black page
sheet_binary = bytes(1 if v >= SHEET else 0 for v in range(256))


def spans(flags, min_len):
    """Runs of truthy entries, bridging gaps of up to 2 entries, at least `min_len` long."""
    out, start, gap = [], None, 0
    for i, f in enumerate(list(flags) + [0, 0, 0]):
        if f:
            start = i if start is None else start
            gap = 0
        elif start is not None:
            gap += 1
            if gap > 2:
                end = i - gap + 1
                if end - start >= min_len:
                    out.append((start, end))
                start, gap = None, 0
    return out


print(f"# {video}: {src_w}x{src_h} px, {points:.0f} pt wide; the sheet's top edge, then rows as top-bottom [left-right], in points")
previous = None
lower = height // 2
frames = []  # (time, sheet top or None, rows) for every frame
for n in range(len(raw) // size):
    grey = raw[n * size:(n + 1) * size]
    frame = grey.translate(binary)
    sheet = grey.translate(sheet_binary)
    # The sheet's top edge: the first pixel row of the lower half that is sheet across the middle.
    top_edge = next((y / PX for y in range(lower, height)
                     if sheet[y * width + width // 4:y * width + 3 * width // 4].count(1) > width // 2 - 4), None)
    busy = [frame[y * width:(y + 1) * width].count(1) > width // 3 for y in range(lower, height)]
    rows = []
    for top, bottom in spans(busy, 20 * PX):
        mid = lower + (top + bottom) // 2
        keys = spans(frame[mid * width:(mid + 1) * width], 15 * PX)
        rows.append(((lower + top) / PX, (lower + bottom) / PX, keys[0][0] / PX, keys[-1][1] / PX))
    t = times[n] if n < len(times) else float("nan")
    frames.append((n, t, top_edge, rows))
    state = (top_edge if rows else None, tuple(rows))
    if state != previous:
        text = "  ".join(f"{a:5.1f}-{b:5.1f} [{l:5.1f}-{r:5.1f}]" for a, b, l, r in rows) or "no keyboard"
        edge = f"sheet {top_edge:5.1f}" if rows and top_edge is not None else "sheet   -  "
        print(f"{t:8.3f}  frame {n:4d}  {edge}  rows {len(rows)}  {text}")
        previous = state

# The judgement. The rows' place in the sheet: the most frequent four-row layout, to the point.
bottom_edge = height / PX
TOLERANCE = 2.0


def relative(top, rows):
    return tuple((round(a - top), round(b - top), round(l), round(r)) for a, b, l, r in rows)


def keyboard(top):
    """A sheet that rises from below the screen's middle (at the middle itself it is the app's
    page, while it launches)."""
    return top is not None and top > lower / PX + 1


layouts = collections.Counter(relative(top, rows) for _, _, top, rows in frames if keyboard(top) and len(rows) == 4)
if not layouts:
    print("FAIL: no frame shows the keyboard's four rows")
    sys.exit(1)
reference = layouts.most_common(1)[0][0]
print("# reference rows in the sheet: " + "  ".join(f"{a}-{b} [{l}-{r}]" for a, b, l, r in reference))


def near(row, want, top):
    a, b, l, r = row
    return (abs(a - (top + want[0])) <= TOLERANCE and abs(b - (top + want[1])) <= TOLERANCE
            and abs(l - want[2]) <= TOLERANCE and abs(r - want[3]) <= TOLERANCE)


def problems(top, rows):
    """What is wrong with one frame: rows missing from their place, and rows out of place."""
    found = []
    for want in reference:
        if top + want[1] > bottom_edge - TOLERANCE:
            continue  # still below the screen while the sheet slides in
        if not any(near(row, want, top) for row in rows):
            found.append(f"row {want[0]}-{want[1]} missing or moved")
    for row in rows:
        if row[1] >= bottom_edge - TOLERANCE:
            continue  # cut by the screen's edge
        if not any(near(row, want, top) for want in reference):
            found.append(f"row {row[0]:.1f}-{row[1]:.1f} [{row[2]:.1f}-{row[3]:.1f}] out of place")
    return found


openings, judged, wrong = 0, 0, 0
showing = False
for n, t, top, rows in frames:
    if not keyboard(top):
        showing = False
        continue
    if not showing:
        showing = True
        openings += 1
    found = problems(top, rows)
    judged += 1
    if found:
        wrong += 1
        print(f"FAIL frame {n:4d} {t:8.3f}  opening {openings}  sheet {top:5.1f}: " + "; ".join(found))
print(f"# {openings} openings, {judged} frames with the keyboard up judged, {wrong} wrong")
if openings < want_openings:
    print(f"FAIL: {openings} openings recorded, {want_openings} expected")
sys.exit(1 if wrong or openings < want_openings else 0)
