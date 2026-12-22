"""The upload's decode step on the 25 real WAVs: ffmpeg against the direct path (branch), bit for bit."""
import glob, statistics, time
import numpy as np
from unittest.mock import patch
from operator_server import openai_api as O
import os
SRC = os.environ.get("OPV_SRC")
paths = sorted(glob.glob("/audio/*.wav"))
rows = []
same = 0
for path in paths:
    data = open(path, "rb").read()
    def timed(fn, n=7):
        best = 1e9
        for _ in range(n):
            t = time.perf_counter(); out = fn(); best = min(best, (time.perf_counter() - t) * 1000)
        return out, best
    if hasattr(O, "decode_wav"):
        with patch.object(O, "decode_wav", return_value=None):
            slow, t_slow = timed(lambda: O.decode(data))
        fast, t_fast = timed(lambda: O.decode(data))
        same += fast.tobytes() == slow.tobytes() and O.decode_wav(data) is not None
        rows.append((t_slow, t_fast))
    else:
        slow, t_slow = timed(lambda: O.decode(data))
        rows.append((t_slow, t_slow))
a, b = [r[0] for r in rows], [r[1] for r in rows]
p90 = lambda v: sorted(v)[round(.9 * (len(v) - 1))]
print(f"[{SRC}] WAV decode, {len(rows)} clips: ffmpeg median {statistics.median(a):.1f} ms, p90 {p90(a):.1f} ms, max {max(a):.1f}" +
      (f" -> direct median {statistics.median(b):.2f} ms, p90 {p90(b):.2f} ms, max {max(b):.2f}; samples identical to ffmpeg's {same}/{len(rows)}" if hasattr(O, "decode_wav") else ""))
