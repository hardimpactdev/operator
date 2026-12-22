#!/usr/bin/env python3
"""Synthetic dark-keyboard screen recordings for test-keyboard-open-report.sh: three openings of a
four-row keyboard sliding in from below, at 3x as the simulator records (no imaging libraries;
ffmpeg encodes the raw grey frames).

Usage: keyboard-open-fixtures.py <folder>
Writes clean.mp4 (every row in place), missing-row.mp4 (the first opening shows its bottom row
only after 10 frames) and inward.mp4 (the first opening's rows sit 12 pt inward for 10 frames,
then settle: the geometry under test must not decide which keyboard is up).
"""
import subprocess
import sys
from pathlib import Path

W_PT, H_PT, SCALE = 440, 956, 3
W, H = W_PT * SCALE, H_PT * SCALE
SHEET_PT, SHEET, KEY = 300, 30, 66
BLACK = bytes(W)
SHEET_ROW = bytes([SHEET]) * W


def key_row(inset):
    """A pixel row through ten keys of 37 pt with 6 pt gaps, `inset` pt in from both sides."""
    row = bytearray(SHEET_ROW)
    left, right = (8 + inset) * SCALE, (432 - inset) * SCALE
    step = (right - left) / 10
    for k in range(10):
        a = int(left + k * step)
        row[a:a + int(step - 6 * SCALE)] = bytes([KEY]) * int(step - 6 * SCALE)
    return bytes(row)


def frame(top, rows, inset=0):
    """The sheet's top edge in points (None: no keyboard) and which of the four rows are drawn."""
    if top is None:
        return BLACK * H
    lines = [BLACK] * H
    y0 = int(top * SCALE)
    for y in range(max(0, y0), min(H, y0 + SHEET_PT * SCALE)):
        lines[y] = SHEET_ROW
    keys = key_row(inset)
    for i in rows:
        a = int((top + 12 + i * 58) * SCALE)
        for y in range(max(0, a), min(H, a + 48 * SCALE)):
            lines[y] = keys
    return b"".join(lines)


def recording(path, first_frames):
    """Three openings; `first_frames(n)` gives (rows, inset) for the first opening's settled frame n."""
    settled = H_PT - SHEET_PT
    frames = []
    for opening in range(3):
        frames += [frame(None, ())] * 3
        for step in range(8):
            frames.append(frame(H_PT - (H_PT - settled) * (step + 1) / 8, range(4)))
        for n in range(14):
            rows, inset = first_frames(n) if opening == 0 else (range(4), 0)
            frames.append(frame(settled, rows, inset))
    frames += [frame(None, ())] * 3
    encoder = subprocess.Popen(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "gray", "-s", f"{W}x{H}",
                                "-r", "30", "-i", "-", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-qp", "0", str(path)],
                               stdin=subprocess.PIPE)
    for data in frames:
        encoder.stdin.write(data)
    encoder.stdin.close()
    if encoder.wait() != 0:
        sys.exit(f"ffmpeg could not write {path}")


folder = Path(sys.argv[1])
folder.mkdir(parents=True, exist_ok=True)
recording(folder / "clean.mp4", lambda n: (range(4), 0))
recording(folder / "missing-row.mp4", lambda n: (range(3) if n < 10 else range(4), 0))
recording(folder / "inward.mp4", lambda n: (range(4), 12 if n < 10 else 0))
