"""Shared helpers for the perf PR probes. Private transcript text is never printed: counts and timings only."""
import json, os, statistics, sys, time
import numpy as np
import torch

CAP_GB = float(os.environ.get("OP_CAP_GB", "8"))
torch.cuda.set_per_process_memory_fraction(min(0.95, CAP_GB * 1e9 / torch.cuda.get_device_properties(0).total_memory))
RATE = 16000
PRIVATE = "/private"
SRC = os.environ.get("OPV_SRC", "?")
now = time.perf_counter
sync = torch.cuda.synchronize


def clips():
    import soundfile as sf
    out = []
    for line in open("/audio/manifest.jsonl"):
        if line.strip():
            row = json.loads(line)
            audio, rate = sf.read("/audio/" + row["file"], dtype="float32")
            assert rate == RATE and audio.ndim == 1
            out.append((row["file"], row["language"], audio))
    return out


def mem(tag=""):
    free, tot = torch.cuda.mem_get_info()
    print(f"[mem {tag}] allocated {torch.cuda.memory_allocated() / 2**30:.2f} GiB, reserved {torch.cuda.memory_reserved() / 2**30:.2f} GiB, "
          f"peak reserved {torch.cuda.max_memory_reserved() / 2**30:.2f} GiB, card free {free / 2**30:.2f} GiB", flush=True)


def best(fn, n=5):
    times = []
    for _ in range(n):
        sync(); t = now(); fn(); sync(); times.append((now() - t) * 1000)
    return min(times)


def med(v):
    return statistics.median(v) if v else float("nan")


def pct(v, p):
    v = sorted(v)
    return v[round(p * (len(v) - 1))] if v else float("nan")


def group(sec):
    return "<6s" if sec < 6 else "6-20s" if sec < 20 else "20-32s" if sec < 32 else ">32s"


GROUPS = ("<6s", "6-20s", "20-32s", ">32s")


def load_cohere():
    """Models with only Cohere (no decision model), as Models.__init__ does it."""
    from transformers import AutoModelForSpeechSeq2Seq, AutoProcessor
    from operator_server import models as M
    m = M.Models.__new__(M.Models)
    m.device = "cuda"
    m.deciders = {}
    m.cohere_processor = AutoProcessor.from_pretrained(M.COHERE.repo, revision=M.COHERE.revision)
    m.cohere = M.on_device(AutoModelForSpeechSeq2Seq.from_pretrained(M.COHERE.repo, revision=M.COHERE.revision, dtype=torch.bfloat16), "cohere", "cuda")
    return m
