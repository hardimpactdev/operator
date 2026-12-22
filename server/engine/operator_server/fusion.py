"""torch.compile for passes that become CUDA graphs (`OPERATOR_SERVER_COMPILE`, models.py).

A captured graph replays the kernels PyTorch launched: about 3,300 for a Gemma pass, most of them
one small elementwise step each, and a pass costs about 15 ms whatever its size because of them.
Inductor fuses those steps, so the graph captured from the compiled pass has about a fifth of
the kernels. Compiling happens at the start only, once per pass shape, and takes about 50 s per
shape on the server's two CPU threads. The compiled code is kept in
`OPERATOR_SERVER_COMPILE_CACHE` (by default `torch-compile` in the data folder; used only when
something is compiled, so a server without the option makes no such folder), and a later start
with the same code and PyTorch loads it instead (about 7 s per shape).

A pass that does not compile, or whose compiled code fails, runs as the plain pass, with one
line in the log: the option can cost speed, never the start.

Fused kernels round differently from the plain ones, like any pass of another shape. So only a
pass whose close calls a guard settles is compiled: Gemma's `tail` (models.py `_rewrite_tail`).
Cohere's encoder and verify passes were measured and left out (`engine/bench/README.md`).
"""
from __future__ import annotations

import importlib
import os
from pathlib import Path

import torch

from .common import log
from .environment import env


def cache_folder() -> str:
    """Where inductor keeps compiled code: OPERATOR_SERVER_COMPILE_CACHE, else `torch-compile` in
    the server's data folder. PyTorch reads TORCHINDUCTOR_CACHE_DIR, and sets it to a folder in
    /tmp when it is imported without one, so that name cannot say what was asked for. It is set
    here, at the first compile: a server that compiles nothing makes no folder."""
    folder = env("OPERATOR_SERVER_COMPILE_CACHE") or str(Path(env("OPERATOR_SERVER_DATA", "/data")) / "torch-compile")
    os.environ["TORCHINDUCTOR_CACHE_DIR"] = folder
    return folder


def fused(function, name: str = "pass", dynamic: bool = False):
    """`function` compiled, to be run while a CUDA graph is captured. It runs without gradients
    and outside inference mode (the passes write fixed buffers in place). When compiling or the
    compiled code fails, this and every later run are the plain `function` (the passes write
    whole positions, so a run after a failed one leaves nothing of it)."""
    state = {"compiled": None, "plain": False}

    def run(*args) -> None:
        if not state["plain"]:
            try:
                if state["compiled"] is None:
                    cache_folder()
                    config = importlib.import_module("torch._dynamo").config
                    for limit in ("recompile_limit", "cache_size_limit"):
                        # One entry per pass shape; the default limit (8) would send later shapes back to plain code.
                        if hasattr(config, limit):
                            setattr(config, limit, max(getattr(config, limit), 1024))
                    state["compiled"] = torch.compile(function, fullgraph=True, dynamic=dynamic)
                with torch.no_grad():
                    state["compiled"](*args)
                return
            except Exception as error:
                state["plain"] = True
                log(f"torch.compile failed for {name} ({type(error).__name__}); it runs uncompiled")
        with torch.no_grad():
            function(*args)

    return run
