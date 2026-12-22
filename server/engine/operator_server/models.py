"""Operator's three model calls on a CUDA GPU, matching operator-stt's local versions.

- Cohere Transcribe: `transcribe(audio, language)` (Model/Cohere.swift: transformers' features,
  greedy, at most 12 tokens per second + 24, long audio split as transformers splits it).
- Whisper Turbo language detection: `detect(audio, minimum_frames)` (Model/Transcriber.swift
  `detect`: log-mel of the audio plus 30 s of silence, the first `size` frames, padded with zeros
  to at least `minimum_frames`; the encoder sees only that window).
- Qwen3.5 or Gemma 4 decisions: `decide(prefix, input, items, threshold, model)` (LM/Cleaner.swift `decide`):
  the client sends token ids, so Operator's prompt lives in one place. Several cleanup models can be
  loaded (`OPERATOR_SERVER_DECISION_MODELS`, default `qwen35-4b`; the first is the default);
  each request names one.
- Qwen3.5 or Gemma 4 rewrite: `rewrite(prefix, input, limit, stop, drafts)` (LM/Cleaner.swift `complete`, Operator
  Dev's Sentence rewrite): greedy tokens after the client's prompt ids, until a stop id or `limit`;
  with `drafts` (the token runs the reply likely copies) speculative, as Text/Speculation.swift.

`OPERATOR_SERVER_SPEECH=off` loads no speech models (decision measurements only).

All calls run on one thread (`Models.run`), one at a time. With CUDA graphs (the default;
`OPERATOR_SERVER_GRAPHS=off` runs transformers' own code) each call replays a few captured graphs
instead of launching thousands of kernels from Python: `cohere_graph.py`, `qwen_graph.py`, and
here Whisper's detection per window bucket (DETECT_EXACT, DETECT_FRAMES).
"""
from __future__ import annotations

import copy
import functools
import math
import os
import time
from collections import OrderedDict
from dataclasses import dataclass

import numpy as np
import torch
from transformers import AutoModelForCausalLM, AutoModelForSpeechSeq2Seq, AutoProcessor, AutoTokenizer

from . import cohere_features, token_validation
from .environment import env
from .common import Cancelled, choose, log, prefix_hash

GRAPHS = env("OPERATOR_SERVER_GRAPHS", "on") != "off"
# Weights: bf16 (fp16 for Whisper), or 8-bit weight-only (torchao; int8 or fp8) to fit 16 GB cards,
# for the models OPERATOR_SERVER_QUANTIZE names (default qwen: speech stays 16-bit and as fast).
# __main__ sets WEIGHTS from settings.py (auto, the web UI's choice, or OPERATOR_SERVER_WEIGHTS).
WEIGHTS = env("OPERATOR_SERVER_WEIGHTS", "bf16")
QUANTIZE = {m.strip() for m in env("OPERATOR_SERVER_QUANTIZE", "qwen").split(",") if m.strip()}


# torch.compile (fusion.py) for the passes named here, comma separated; "off" (the default) for
# none. "gemma-tail": the one-pass rewrite's passes, a third faster, for about 10 minutes of
# compiling at the first start with new code and about 70 s more at every later start.
COMPILE = frozenset(part.strip() for part in env("OPERATOR_SERVER_COMPILE", "off").split(",")) - {"", "off"}
COMPILE_PARTS = frozenset({"gemma-tail"})


def quantized(name: str) -> bool:
    return WEIGHTS not in ("", "bf16") and name in QUANTIZE


def on_device(model: torch.nn.Module, name: str, device: str) -> torch.nn.Module:
    """The model on the GPU, in 8-bit when configured: converted on the CPU first, so the GPU never
    holds the 16-bit weights (that peak alone would not fit a 16 GB card)."""
    return quantize(model.eval(), name).to(device) if quantized(name) else model.to(device).eval()


def quantize(model: torch.nn.Module, name: str) -> torch.nn.Module:
    """8-bit weights for every linear layer of `name` (OPERATOR_SERVER_WEIGHTS=int8|fp8); bf16 leaves it as it is."""
    if not quantized(name):
        return model
    from torchao.quantization import Float8WeightOnlyConfig, Int8WeightOnlyConfig, quantize_
    config = {"int8": Int8WeightOnlyConfig, "fp8": Float8WeightOnlyConfig}[WEIGHTS]()
    # Qwen's output layer stays 16-bit: unpacking its 248k-word vocabulary on every call costs 1.2 GB.
    quantize_(model, config, filter_fn=lambda module, fqn: isinstance(module, torch.nn.Linear) and "lm_head" not in fqn)
    torch.cuda.empty_cache()
    return model

RATE = 16000
# Cohere Transcribe's languages (its config's supported_languages; SpeechRouting.cohereLanguages).
COHERE_LANGUAGES = ("en", "fr", "de", "es", "it", "pt", "nl", "pl", "el", "ar", "ja", "zh", "vi", "ko")
WINDOW_FRAMES = 3000  # Whisper's 30 s window, 100 mel frames per second
# Whisper detection graphs, all captured in warm_up (a graph per 10-frame length cost ~110 ms and
# ~14 MB on first use, up to 200 of them). A window of exactly 1000 or 3000 frames (the Mac's 10 s,
# or 30 s) has its own graph; any other runs in the smallest bucket that holds it, where the
# encoder and the decoder's cross-attention mask the frames past the window, so the result is the
# window's own up to rounding (the masked attention kernel differs: probabilities within ~0.01).
DETECT_EXACT = (1000, WINDOW_FRAMES)
DETECT_FRAMES = (1500, 2000, 2500, WINDOW_FRAMES)


@dataclass(frozen=True)
class Pin:
    key: str
    repo: str
    revision: str


# Pinned like whisper/Resources/models.json. Cohere Transcribe 2 (Apache 2.0, ungated).
COHERE = Pin("cohere-transcribe", "CohereLabs/cohere-transcribe-2.0", "48365bd792a8542f8a833ee468c261106a9dc80d")
QWEN = Pin("qwen35-4b", "Qwen/Qwen3.5-4B", "851bf6e806efd8d0a36b00ddf55e13ccb7b8cd0a")
QWEN9 = Pin("qwen35-9b", "Qwen/Qwen3.5-9B", "c202236235762e1c871ad0ccb60c8ee5ba337b9a")
GEMMA4_E2B = Pin("gemma4-e2b", "google/gemma-4-E2B-it", "4adf15748de9e1a0097b6274cee9c15836c41c37")
DECIDERS = {pin.key: pin for pin in (QWEN, QWEN9, GEMMA4_E2B)}
SPEECH = env("OPERATOR_SERVER_SPEECH", "on") != "off"


def decision_models() -> list[Pin]:
    keys = [k.strip() for k in env("OPERATOR_SERVER_DECISION_MODELS", QWEN.key).split(",") if k.strip()]
    unknown = [k for k in keys if k not in DECIDERS]
    if unknown or not keys:
        raise SystemExit(f"OPERATOR_SERVER_DECISION_MODELS: unknown {unknown}; known: {', '.join(DECIDERS)}")
    return [DECIDERS[k] for k in keys]


class QuantizedEmbedding4Bit(torch.nn.Module):
    """Row-wise 4-bit affine quantized nn.Embedding (packs 2 uint4 values per uint8)."""

    def __init__(self, emb: torch.nn.Embedding):
        super().__init__()
        self.num_embeddings = emb.num_embeddings
        self.embedding_dim = emb.embedding_dim
        self.padding_idx = emb.padding_idx
        self.register_buffer("embed_scale", getattr(emb, "embed_scale", None))
        w = emb.weight.detach().float()
        lo = w.amin(dim=-1, keepdim=True)
        hi = w.amax(dim=-1, keepdim=True)
        scale = ((hi - lo) / 15.0).clamp(min=1e-8)
        q = ((w - lo) / scale).round().clamp(0, 15).to(torch.uint8)
        packed = (q[:, 0::2] | (q[:, 1::2] << 4)).contiguous()
        self.register_buffer("qweight", packed)
        self.register_buffer("scale", scale.squeeze(-1).to(torch.bfloat16))
        self.register_buffer("bias", lo.squeeze(-1).to(torch.bfloat16))

    def forward(self, input_ids: torch.Tensor) -> torch.Tensor:
        packed = self.qweight[input_ids]
        lo = (packed & 0x0F).to(torch.bfloat16)
        hi = (packed >> 4).to(torch.bfloat16)
        out = torch.stack((lo, hi), dim=-1).flatten(-2)
        out = out * self.scale[input_ids].unsqueeze(-1) + self.bias[input_ids].unsqueeze(-1)
        if self.embed_scale is not None:
            out = out * self.embed_scale
        return out


def quantize_gemma4_embeddings(model: torch.nn.Module) -> None:
    lm_head_w = getattr(getattr(model, "lm_head", None), "weight", None)
    for parent in model.modules():
        for name, child in list(parent.named_children()):
            if isinstance(child, torch.nn.Embedding) and child.weight.numel() >= 1_000_000 and child.weight is not lm_head_w:
                if child.embedding_dim % 2 == 0:
                    setattr(parent, name, QuantizedEmbedding4Bit(child))


# Gemma: drafted rewrites in one pass per draft (gemma4_graph `tail`) and decisions on the output
# layer's rows of their allowed tokens (`pick`); "off" keeps the passes from before them (key/value
# passes for the prompt, then verify passes of at most 33 tokens; the whole output layer).
GEMMA_TAIL = env("OPERATOR_SERVER_GEMMA_TAIL", "on") != "off"
# A token whose two best logits in a `tail` pass are closer than this is decided by the older
# passes (0: never; see `_rewrite_tail`). Over 10,000 tokens the widest gap at which the two
# differed was 0.52 (0.69 with OPERATOR_SERVER_COMPILE=gemma-tail); 1 token in 210 is under 1.0.
GEMMA_TIE_GAP = float(env("OPERATOR_SERVER_GEMMA_TIE_GAP", "1.0"))
DRAFT_WIDTH = 128       # drafted tokens per pass at most (gemma4_graph.TAIL_KEEP[-1] - 1)
# Drafted tokens after the reply's last 0 to 3 tokens were found in the drafts (PromptLookup).
TAIL_DRAFTS = (16, 32, 64, 128)
CLOSE_CALLS = 2         # close calls a rewrite settles one by one; the next sends it to the older passes whole
TAIL_HEAD = 383         # prompt tokens a pass takes with a whole draft (TAIL_TOKENS[-1] - TAIL_KEEP[-1])
PREFILL = (64, 32, 16, 8, 4, 2, 1)  # gemma4_graph.PREFILL


class Decider:
    """One cleanup model for decisions: weights, tokenizer, prefilled prefixes (and its graphs)."""

    def __init__(self, pin: Pin, device: str):
        self.pin = pin
        self.device = device
        self.tokenizer = AutoTokenizer.from_pretrained(pin.repo, revision=pin.revision)
        if pin == GEMMA4_E2B:
            m = AutoModelForCausalLM.from_pretrained(pin.repo, revision=pin.revision, dtype=torch.bfloat16).eval()
            for attr in ("vision_tower", "audio_tower", "embed_vision", "embed_audio"):
                if hasattr(m, "model") and hasattr(m.model, attr):
                    setattr(m.model, attr, None)
            quantize_gemma4_embeddings(m)
            m = m.to(device)
            torch.cuda.empty_cache()
            self.model = m
        else:
            self.model = on_device(AutoModelForCausalLM.from_pretrained(pin.repo, revision=pin.revision, dtype=torch.bfloat16), "qwen", device)
        self.vocab_size = self.model.get_input_embeddings().weight.shape[0]
        self.prefix_lengths: dict[str, int] = {}
        # Exact prefixes by hash, ordered by last registration or validated use.
        self.prefixes: OrderedDict[str, object] = OrderedDict()
        if GRAPHS:
            if pin == GEMMA4_E2B:
                from .gemma4_graph import GraphedGemma4
                self.graph = GraphedGemma4(self.model, max_graph_tokens=9, max_verify=33, compile="gemma-tail" in COMPILE)
            else:
                from .qwen_graph import GraphedQwen
                self.graph = GraphedQwen(self.model, max_graph_tokens=9)

    def tokens(self) -> dict[str, int]:
        """The token ids the client's prompt relies on; a client whose tokenizer differs gets no decisions."""
        names = ["<|im_start|>", "<|im_end|>", "<think>", "</think>"]
        if self.pin == GEMMA4_E2B:
            names = ["<|turn>", "<turn|>"]
        tokens = {name: self.tokenizer.convert_tokens_to_ids(name) for name in names + list("0123456789")}
        if self.pin == GEMMA4_E2B:
            # PromptTokens.special uses these wire names for both model families.
            tokens.update({"<|im_start|>": tokens["<|turn>"], "<|im_end|>": tokens["<turn|>"]})
        return tokens

    def warm_up(self) -> None:
        if GRAPHS:
            self.graph.capture(range(1, self.graph.max_graph_tokens + 1))
            if self.pin == GEMMA4_E2B:
                from .gemma4_graph import PREFILL, VERIFY_BUCKETS
                self.graph.capture(PREFILL, mode="kv")
                self.graph.capture(VERIFY_BUCKETS, every=True)
                if GEMMA_TAIL:
                    self.graph.capture_tails()
            else:
                self.graph.capture(range(2, self.graph.max_verify + 1), every=True)
        ids = self.tokenizer("Warm up.\n").input_ids
        digest = self.add_prefix(ids)
        self.decide(digest, self.tokenizer("Text: hi\n1: ").input_ids,
                    [{"forced": [], "allowed": [self.tokens()["0"], self.tokens()["1"]]}], 0.3)
        self.prefixes.pop(digest, None)
        self.prefix_lengths.pop(digest, None)
        if GRAPHS:
            self.graph.forget(digest)

    @torch.inference_mode()
    def add_prefix(self, ids: list[int]) -> str:
        token_validation.token_ids(ids, self.vocab_size)
        digest = prefix_hash(ids)
        if digest not in self.prefixes:
            if GRAPHS:
                self.graph.add_prefix(digest, ids)
                self.prefixes[digest] = len(ids)
            else:
                self.prefixes[digest] = self.model(torch.tensor([ids], device=self.device), use_cache=True).past_key_values
            self.prefix_lengths[digest] = len(ids)
            # Decisions use one prefix; each dictation's rewrite adds its own (the reference line).
            while len(self.prefixes) > 16:
                old, _ = self.prefixes.popitem(last=False)
                self.prefix_lengths.pop(old, None)
                if GRAPHS:
                    self.graph.forget(old)
        self.prefixes.move_to_end(digest)
        return digest

    @torch.inference_mode()
    def decide(self, digest: str, ids: list[int], items: list[dict], threshold: float) -> tuple[list[int], list[list[float]]]:
        """One digit per item by constrained decoding: the input and the first item's forced tokens
        are one prefill; each further item is one pass over the chosen digit and its forced tokens."""
        token_validation.decision(ids, items, threshold, self.vocab_size, self.prefix_lengths[digest])
        self.prefixes.move_to_end(digest)
        if GRAPHS:
            position = self.graph.begin(digest)
        else:
            cache = copy.deepcopy(self.prefixes[digest])
        choices: list[int] = []
        probabilities: list[list[float]] = []
        for item in items:
            ids = ids + list(item["forced"])
            allowed = list(item["allowed"])
            picked = None
            if GRAPHS:
                # Gemma: the output layer's rows of the allowed tokens only (the same passes and logits).
                picked = self.graph.pick(ids, position, allowed) if self.tail else None
                logits = self.graph.run(ids, position)[0] if picked is None else None
                position += len(ids)
            else:
                out = self.model(torch.tensor([ids], device=self.device), past_key_values=cache, use_cache=True)
                cache = out.past_key_values
                logits = out.logits[0, -1]
            p = (logits[allowed] if picked is None else picked).float().softmax(-1).tolist()
            best = choose(p, threshold)
            choices.append(best)
            probabilities.append(p)
            ids = [allowed[best]]
        return choices, probabilities

    @torch.inference_mode()
    def rewrite(self, digest: str, ids: list[int], limit: int, stop: list[int], drafts: list[list[int]] | None = None,
                width: int | None = None) -> list[int]:
        """Greedy tokens after the prefix and `ids`, without the stop token: one prefill, then one
        pass (one graph replay) per token, or with `drafts` several per pass (`speculate`; on
        Gemma `_rewrite_tail`, at most `width` drafted tokens per pass). The client decodes them
        with the same tokenizer. The tokens do not depend on `drafts` or `width`."""
        token_validation.rewrite(ids, limit, stop, drafts, self.vocab_size, self.prefix_lengths[digest])
        if width is not None and (type(width) is not int or not 1 <= width <= DRAFT_WIDTH):
            raise ValueError(f"width must be in 1…{DRAFT_WIDTH}")
        self.prefixes.move_to_end(digest)
        stop_ids = set(stop)
        out: list[int] = []
        if GRAPHS:
            position = self.graph.begin(digest)
            if drafts and drafts[0] and self.tail:
                return self._rewrite_tail(position, ids, limit, stop_ids, drafts, width or DRAFT_WIDTH)
            if drafts:
                return self._rewrite_older(position, ids, limit, stop_ids, drafts)
            logits = self.graph.run(ids, position)[0]
            position += len(ids)
        else:
            cache = copy.deepcopy(self.prefixes[digest])
            result = self.model(torch.tensor([ids], device=self.device), past_key_values=cache, use_cache=True)
            cache, logits = result.past_key_values, result.logits[0, -1]

        while len(out) < limit:
            token = int(logits.argmax())
            if token in stop_ids:
                break
            out.append(token)
            if GRAPHS:
                logits = self.graph.run([token], position)[0]
                position += 1
            else:
                result = self.model(torch.tensor([[token]], device=self.device), past_key_values=cache, use_cache=True)
                cache, logits = result.past_key_values, result.logits[0, -1]
        return out

    def _rewrite_older(self, position: int, ids: list[int], limit: int, stop_ids: set[int], drafts: list[list[int]],
                       until: int | None = None) -> list[int]:
        """A drafted rewrite on the verify passes of at most 33 tokens: on Gemma the prompt's rest
        through key/value passes and the first draft through one verify pass (`tail_ids`), then
        `speculate`. `until`: return once that many tokens are out; the passes up to there are
        the ones a whole call makes, so the tokens are the whole call's first ones."""
        if drafts[0] and hasattr(self.graph, "tail_ids"):
            first_draft = drafts[0][: min(self.graph.max_verify - 1, limit)]
            combined = ids + first_draft
            if len(combined) <= 512 and position + len(combined) <= self.graph.max_tokens:
                choices = self.graph.tail_ids(combined, position, keep=len(first_draft) + 1)
                kept = 0
                while kept < len(first_draft) and first_draft[kept] == choices[kept]:
                    kept += 1
                prefix_out: list[int] = []
                for tok in first_draft[:kept]:
                    if tok in stop_ids:
                        return prefix_out
                    prefix_out.append(tok)
                    if len(prefix_out) >= limit or (until is not None and len(prefix_out) >= until):
                        return prefix_out
                nxt = choices[kept]
                if nxt in stop_ids or len(prefix_out) >= limit:
                    return prefix_out
                rest = self.speculate(nxt, position + len(ids) + kept, limit - len(prefix_out), stop_ids,
                                      PromptLookup(drafts, lengths=(8, 16, 24, 32)), None if until is None else until - len(prefix_out))
                return prefix_out + rest
        logits = self.graph.run(ids, position)[0]
        position += len(ids)
        lengths = (8, 16, 24, 32) if hasattr(self.graph, "verify_ids") else None
        return self.speculate(int(logits.argmax()), position, limit, stop_ids, PromptLookup(drafts, lengths=lengths), until)

    @property
    def tail(self) -> bool:
        """Whether drafted rewrites and decisions use the Gemma graph's one-pass `tail` and `pick`."""
        return GEMMA_TAIL and hasattr(self.graph, "tail")

    # Rewrites through `_rewrite_tail`, the close calls in them, and the rewrites that went to
    # the older passes whole (a third close call, or a size no `tail` pass holds).
    tail_calls = 0
    close_calls = 0
    older_calls = 0
    # Tests and measurements set a list: every pass's kept tokens and their gaps are appended.
    trace: list | None = None

    def _rewrite_tail(self, position: int, ids: list[int], limit: int, stop: set[int], drafts: list[list[int]], width: int) -> list[int]:
        """Greedy tokens after `ids` on Gemma, a pass per draft: what is left of the prompt and up
        to `width` drafted tokens go through one `tail` pass, and the drafted tokens are kept
        while they are the greedy ones. The token after the last kept one comes from the same
        pass. The first draft is the text from its start; each later one continues where the
        reply's last tokens occur in the drafts (`PromptLookup`), longer the more tokens match:
        a pass costs about the same for 16 drafted tokens as for 33, so a long draft that fails
        loses little.

        A pass of another shape rounds differently, so a token whose two best logits are closer
        than `GEMMA_TIE_GAP` could come out the other way on the older passes (`_rewrite_older`,
        the rewrite before `tail` existed). At such a close call the older passes run from the
        call's start up to that token and decide it; `tail` passes go on after it. The third
        close call in one rewrite gives the whole rewrite to the older passes."""
        graph = self.graph
        self.tail_calls += 1
        start = position
        lookup = PromptLookup(drafts, lengths=tuple(min(n, width) for n in TAIL_DRAFTS))
        out: list[int] = []
        pending = list(ids)
        settled = 0
        guess = drafts[0][: min(width, limit)]  # the first draft: the text from its start
        while True:
            # A long rest of the prompt: its start through the key/value-only graphs, so the pass
            # that reads the first token can carry a whole draft.
            while len(pending) > TAIL_HEAD:
                size = next(s for s in PREFILL if s < len(pending))
                graph.prefill(pending[:size], position)
                pending, position = pending[size:], position + size
            if not guess and len(pending) == 1:
                # Nothing to draft: one token through the one-token graph.
                logits = graph.run(pending, position)[0]
                best = logits.topk(2).values.float()
                result = [int(logits.argmax())], [float(best[0] - best[1])]
            else:
                result = graph.tail(pending + guess, position, len(guess) + 1)
                while result is None and guess:
                    guess = guess[: len(guess) // 2]  # near the buffers' end: a shorter pass
                    result = graph.tail(pending + guess, position, len(guess) + 1)
            if result is None:
                self.older_calls += 1  # no pass holds the call: the older passes take any size
                return self._rewrite_older(start, ids, limit, stop, drafts)
            choices, gaps = result
            kept = 0
            while kept < len(guess) and guess[kept] == choices[kept]:
                kept += 1
            if self.trace is not None:
                self.trace.append((choices[: kept + 1], gaps[: kept + 1]))
            close = next((k for k, gap in enumerate(gaps[: kept + 1]) if gap < GEMMA_TIE_GAP), None)
            if close is not None:
                self.close_calls += 1
                if settled == CLOSE_CALLS:
                    self.older_calls += 1
                    return self._rewrite_older(start, ids, limit, stop, drafts)
                settled += 1
                known = out + guess[:close]
                if any(token in stop for token in known):
                    return known[: next(i for i, token in enumerate(known) if token in stop)][:limit]
                if len(known) >= limit:
                    return known[:limit]
                # The older passes from the call's start, up to and with the close token.
                older = self._rewrite_older(start, ids, limit, stop, drafts, len(known) + 1)
                if len(older) <= len(known) or len(older) >= limit:
                    return older  # they stopped there (a stop token, or the limit)
                out = older
                position, pending = start + len(ids) + len(out) - 1, [out[-1]]
            else:
                position += len(pending) + kept
                for token in guess[:kept]:
                    if token in stop:
                        return out
                    out.append(token)
                    if len(out) >= limit:
                        return out
                token = choices[kept]
                if token in stop:
                    return out
                out.append(token)
                if len(out) >= limit:
                    return out
                pending = [token]
            guess = lookup.draft(out, limit - len(out))

    def speculate(self, token: int, position: int, limit: int, stop: set[int], lookup: "PromptLookup",
                  until: int | None = None) -> list[int]:
        """Text/Speculation.swift `SpeculativeGreedy` on the graphs: the last token and a draft go
        through one verify graph; drafted tokens are kept while they equal the greedy choice. When
        one differs, the linear layers' states go back and the kept tokens run again (their states
        after the window are not kept), and that pass gives the next token. `until`: return once
        that many tokens are out (the passes up to there are a whole call's)."""
        graph = self.graph
        out: list[int] = []
        while True:
            if token in stop:
                return out
            out.append(token)
            if len(out) >= limit or (until is not None and len(out) >= until):
                return out
            guess = lookup.draft(out, min(graph.max_verify - 1, limit - len(out)))
            if not guess:
                token = int(graph.run([token], position)[0].argmax())
                position += 1
                continue
            window = [token] + guess
            # Gemma masks rejected keys by position. Qwen's recurrent state must be replayed.
            recurrent = not hasattr(graph, "verify_ids")
            if recurrent:
                graph.snapshot()
                choices = graph.verify(window, position).argmax(-1).tolist()
            else:
                choices = graph.verify_ids(window, position)
            kept = 0
            while kept < len(guess) and guess[kept] == choices[kept]:
                kept += 1
            if recurrent and kept < len(guess):
                graph.rollback()
                choices[kept] = int(graph.run(window[: kept + 1], position)[0].argmax())
            position += kept + 1
            for drafted in guess[:kept]:
                if drafted in stop:
                    return out
                out.append(drafted)
                if len(out) >= limit or (until is not None and len(out) >= until):
                    return out
            token = choices[kept]


class PromptLookup:
    """Text/Speculation.swift `PromptLookup`: guesses the reply's next tokens where its last 1–3
    tokens occur in the sources (the transcript with its end-of-turn token first). Unlike the
    Mac, no guess without a match (`LENGTHS[0]` is 0): a wrong guess costs a second pass here."""

    LENGTHS = (0, 3, 4, 8)

    def __init__(self, sources: list[list[int]], lengths: tuple[int, ...] | None = None):
        self.sources = [list(s) for s in sources if s]
        self.lengths = lengths or self.LENGTHS
        self.cursor = 0

    def draft(self, reply: list[int], count: int) -> list[int]:
        if count <= 0:
            return []
        for n in range(min(len(self.lengths) - 1, len(reply)), 0, -1):
            suffix = reply[-n:]
            for index, source in enumerate(self.sources):
                at = self.match(suffix, source, self.cursor if index == 0 else 0)
                if at is None:
                    continue
                if index == 0:
                    self.cursor = at
                return source[at : min(at + min(count, self.lengths[n]), len(source))]
        source = self.sources[0] if self.sources else []
        return source[self.cursor : min(self.cursor + min(count, self.lengths[0]), len(source))]

    @staticmethod
    def match(suffix: list[int], source: list[int], near: int) -> int | None:
        """The position after an occurrence of `suffix` with tokens after it: the first at or
        after `near`, else the last before it."""
        n = len(suffix)
        before = None
        for start in range(len(source) - n):
            if source[start : start + n] == suffix:
                if start + n >= near:
                    return start + n
                before = start + n
        return before


COHERE_EOS = 3  # cohere_graph.EOS
# Log-mel features: "cpu" is the processor's own code; "gpu" is cohere_features.GpuFeatures.
MEL = env("OPERATOR_SERVER_MEL", "cpu")


@dataclass
class HeardChunk:
    """One chunk a pass decoded: its samples' range, what the decoding depended on, and its tokens."""
    start: int
    end: int
    prompt: tuple[int, ...]
    limit: int
    mode: str
    tokens: list[int]
    samples: np.ndarray | None  # a complete chunk's own copy; None for the recording's last chunk


class TranscribeSession:
    """What one stream's passes over its growing recording leave for the next pass.

    - `complete`: the chunks before the last. The extractor cuts a chunk at the quietest 0.1 s of
      its 35 s stretch's last 5 s, so such a chunk no longer changes when samples are added. It is
      used again only when its range, its samples (compared value by value), the prompt (language
      and mode) and the token limit are the ones it was decoded with.
    - `open`: the last chunk of the last pass. Its tokens are only a draft: the new pass decodes
      the chunk's new audio and keeps a drafted token only where it is the greedy one.

    A session belongs to one stream and is never shared. `cancelled`: asked before each chunk
    that needs the model; True ends the pass with `Cancelled` (what was decoded stays kept)."""

    def __init__(self, cancelled=None):
        self.complete: dict[int, HeardChunk] = {}
        self.open: HeardChunk | None = None
        self.cancelled = cancelled
        # The last pass: chunks used again, chunks decoded, decoder passes, positions the tie guard decided.
        self.reused = self.decoded = self.passes = self.ties = 0

    def begin(self, spans: list[tuple[int, int]]) -> None:
        self.reused = self.decoded = self.passes = self.ties = 0
        # A chunk that the recording's cuts no longer have cannot match again.
        starts = {start for start, _ in spans[:-1]}
        for start in [start for start in self.complete if start not in starts]:
            del self.complete[start]

    def kept(self, start: int, end: int, prompt: list[int], limit: int, mode: str, samples: np.ndarray) -> list[int] | None:
        chunk = self.complete.get(start)
        if (chunk is None or chunk.end != end or chunk.prompt != tuple(prompt) or chunk.limit != limit or chunk.mode != mode
                or chunk.samples is None or not np.array_equal(chunk.samples, samples)):
            return None
        self.reused += 1
        return chunk.tokens

    def draft(self, start: int, prompt: list[int], mode: str) -> list[int] | None:
        """An earlier pass's tokens for the chunk at `start`, as they would follow `prompt`. With
        Automatic the earlier prompt ends before the language token, which then opens the tokens:
        a pass with that language set continues the same sequence."""
        for chunk in (self.open, self.complete.get(start)):
            if chunk is None or chunk.start != start or chunk.mode != mode:
                continue
            row = list(chunk.prompt) + chunk.tokens
            if len(row) > len(prompt) and row[: len(prompt)] == list(prompt):
                return row[len(prompt):]
        return None

    def keep(self, start: int, end: int, prompt: list[int], limit: int, mode: str, tokens: list[int],
             samples: np.ndarray | None, passes: int = 0, ties: int = 0) -> None:
        self.decoded += 1
        self.passes += passes
        self.ties += ties
        chunk = HeardChunk(start, end, tuple(prompt), limit, mode, list(tokens), None if samples is None else samples.copy())
        if samples is None:
            self.open = chunk
        else:
            self.complete[start] = chunk
            if self.open is not None and self.open.start == start:
                self.open = None


class Models:
    def __init__(self, device: str = "cuda"):
        self.device = device
        if COMPILE - COMPILE_PARTS:
            raise SystemExit(f"OPERATOR_SERVER_COMPILE: unknown {sorted(COMPILE - COMPILE_PARTS)}; known: {', '.join(sorted(COMPILE_PARTS))}")
        started = time.perf_counter()
        self.deciders = {pin.key: Decider(pin, device) for pin in decision_models()}
        self.default_decider = next(iter(self.deciders))
        if not SPEECH:
            log(f"decision models {', '.join(self.deciders)} loaded in {time.perf_counter() - started:.1f} s, {torch.cuda.memory_allocated() / 1e9:.1f} GB (no speech models)")
            return
        self.cohere_processor = AutoProcessor.from_pretrained(COHERE.repo, revision=COHERE.revision)
        self.cohere = on_device(AutoModelForSpeechSeq2Seq.from_pretrained(
            COHERE.repo, revision=COHERE.revision, dtype=torch.bfloat16), "cohere", device)
        if GRAPHS:
            from .cohere_graph import GraphedCohere
            self.cohere_graph = GraphedCohere(self.cohere)
        log(f"models loaded in {time.perf_counter() - started:.1f} s, {torch.cuda.memory_allocated() / 1e9:.1f} GB")

    @staticmethod
    def gpu_memory() -> dict:
        """The GPU's memory as the admin API shows it (bytes)."""
        free, total = torch.cuda.mem_get_info()
        return {"name": torch.cuda.get_device_name(0), "total": total, "free": free,
                "allocated": torch.cuda.memory_allocated(), "reserved": torch.cuda.memory_reserved()}

    def decider(self, key: str | None) -> Decider:
        """The decision model a request names (None: the default)."""
        decider = self.deciders.get(key or self.default_decider)
        if decider is None:
            raise KeyError(key)
        return decider

    def warm_up(self) -> None:
        """Compiles kernels (flash-linear-attention's take ~20 s on the first prefill) and captures the
        CUDA graphs (about 20 s) before clients arrive."""
        started = time.perf_counter()
        for decider in self.deciders.values():
            decider.warm_up()
        if not SPEECH:
            torch.cuda.empty_cache()
            log(f"warm-up {time.perf_counter() - started:.1f} s")
            return
        if GRAPHS:
            prompt_len = len(self.cohere_processor.apply_transcription_request(
                np.zeros(RATE, dtype=np.float32), language="en", transcript_mode="clean")["decoder_input_ids"][0])
            self.cohere_graph.warm_up((prompt_len, prompt_len - 1))  # Automatic leaves out <|unklang|>
        silence = np.zeros(RATE, dtype=np.float32)
        self.transcribe(silence, "en")
        self.detect(silence)
        # Loading and graph capture leave cached blocks (e.g. weights before 8-bit conversion): hand them back.
        torch.cuda.empty_cache()
        log(f"warm-up {time.perf_counter() - started:.1f} s")

    @staticmethod
    def sync() -> None:
        torch.cuda.synchronize()

    def probe(self) -> None:
        """A tiny call that fails or hangs when the GPU does (the server's watchdog)."""
        torch.ones(1, device=self.device).add_(1).item()

    # MARK: Cohere Transcribe

    def transcribe(self, audio: np.ndarray, language: str | None = None, transcript_mode: str = "clean") -> str:
        return self.transcribe_auto(audio, language, transcript_mode)[0]

    @torch.inference_mode()
    def transcribe_auto(self, audio: np.ndarray, language: str | None, transcript_mode: str = "clean",
                        session: "TranscribeSession | None" = None) -> tuple[str, str]:
        """Text and language of `audio`: in `language` when Cohere knows it. Otherwise (Automatic) the
        first chunk's prompt goes without its language token (<|unklang|>), so the model writes that
        token itself in the same pass, and the text follows as with that language set; the later
        chunks of long audio are decoded in the first chunk's language. Returns the code given or
        the one the model wrote ("auto" only if it wrote no language token).

        `session`: one stream's earlier passes over the same recording while it grew. Chunks that
        are complete and unchanged are not decoded again, and the last chunk's earlier tokens are
        the draft for its new pass. The text is the same with a session or without one."""
        code = (language or "").split("-")[0].split("_")[0].lower()
        lang = code if code in COHERE_LANGUAGES else None
        if not GRAPHS:
            return self._transcribe_eager(audio, lang, transcript_mode)
        spans = cohere_features.chunk_spans(audio, self.cohere_processor.feature_extractor)
        prompt = self.cohere_prompt(lang, transcript_mode)
        max_new = int(12 * min(len(audio) / RATE, 35) + 24)
        if session is not None:
            session.begin(spans)
        last = len(spans) - 1
        out: list[list[int]] = []
        rows = list(range(len(spans)))
        if lang is None:
            start = prompt[:-1]
            first = start + self._chunk(audio, spans[0], start, max_new + 1, transcript_mode, session, last == 0)
            lang = self.language_codes.get(first[len(prompt) - 1]) if len(first) >= len(prompt) else None
            if lang is not None:
                # The prompt as with the language set: the model's own row 0, the rest in its language.
                prompt = prompt[:-1] + [first[len(prompt) - 1]]
                out, rows = [first], rows[1:]
        for row in rows:
            out.append(prompt + self._chunk(audio, spans[row], prompt, max_new, transcript_mode, session, row == last))
        # Rows open with their prompt, as `generate` returns them: the processor's `decode` reads the
        # language from it (it raises "Sequence 0 has no language token" without it).
        index = [(0, None)] if len(spans) == 1 else [(0, i) for i in range(len(spans))]
        text = self.cohere_processor.decode(out, skip_special_tokens=True, audio_chunk_index=index)
        if isinstance(text, list):
            text = text[0]
        return text.strip(), (lang or "auto")

    @staticmethod
    def transcribe_session(cancelled=None) -> "TranscribeSession":
        """A stream's session for `transcribe_auto` (openai_api keeps one per socket)."""
        return TranscribeSession(cancelled)

    def cohere_prompt(self, lang: str | None, transcript_mode: str) -> list[int]:
        """The decoder prompt of every chunk (the audio does not change it)."""
        key = (lang, transcript_mode)
        if key not in self._cohere_prompts:
            self._cohere_prompts[key] = self.cohere_processor.apply_transcription_request(
                np.zeros(RATE, dtype=np.float32), language=lang, transcript_mode=transcript_mode)["decoder_input_ids"][0].tolist()
        return list(self._cohere_prompts[key])

    @functools.cached_property
    def _cohere_prompts(self) -> dict:
        return {}

    def _chunk(self, audio: np.ndarray, span: tuple[int, int], prompt: list[int], limit: int, mode: str,
               session: "TranscribeSession | None", last: bool) -> list[int]:
        """The greedy tokens of one chunk after `prompt` (without the end token)."""
        from .cohere_graph import ENCODER_FRAMES
        start, end = span
        samples = audio[start:end]
        draft = None
        if session is not None:
            kept = session.kept(start, end, prompt, limit, mode, samples)
            if kept is not None:
                return list(kept)
            if session.cancelled is not None and session.cancelled():
                raise Cancelled()
            draft = session.draft(start, prompt, mode)
        features, mask = self._features(samples, mode)
        if features.shape[1] > ENCODER_FRAMES[-1]:
            # No chunk of the pinned extractor is this long (35 s is 3,501 frames): transformers' own code.
            ids = self.cohere.generate(input_features=features, attention_mask=mask,
                                       decoder_input_ids=torch.tensor([prompt], device=self.device), max_new_tokens=limit)
            tokens = ids[0].tolist()[len(prompt):]
            tokens = tokens[: tokens.index(COHERE_EOS)] if COHERE_EOS in tokens else tokens
        elif draft:
            tokens = self.cohere_graph.generate(features, mask, prompt, limit, draft)
        else:
            tokens = self.cohere_graph.generate(features, mask, prompt, limit)
        if session is not None:
            session.keep(start, end, prompt, limit, mode, tokens, None if last else samples,
                         getattr(self.cohere_graph, "passes", 0), getattr(self.cohere_graph, "ties", 0))
        return tokens

    def _features(self, samples: np.ndarray, mode: str) -> tuple[torch.Tensor, torch.Tensor]:
        """One chunk's features and mask on the GPU, as the processor gives them for the chunk alone."""
        if MEL == "gpu" and self.device != "cpu":
            if self._gpu_features is None:
                self._gpu_features = cohere_features.GpuFeatures(self.cohere_processor.feature_extractor, self.device)
            features, mask = self._gpu_features(samples)
            return features.to(torch.bfloat16), mask
        inputs = self.cohere_processor.apply_transcription_request(samples, language=None, transcript_mode=mode)
        return (inputs["input_features"].to(self.device, dtype=torch.bfloat16), inputs["attention_mask"].to(self.device))

    _gpu_features = None

    def _transcribe_eager(self, audio: np.ndarray, lang: str | None, transcript_mode: str) -> tuple[str, str]:
        """`transcribe_auto` on transformers' own code (OPERATOR_SERVER_GRAPHS=off): all chunks in one batch."""
        inputs = self.cohere_processor.apply_transcription_request(audio, language=lang, transcript_mode=transcript_mode)
        chunks = inputs.pop("audio_chunk_index", None)
        prompts = inputs.pop("decoder_input_ids").tolist()
        rows = list(range(len(prompts)))
        max_new = int(12 * min(len(audio) / RATE, 35) + 24)
        out = []
        if lang is None:
            first = self._generate(inputs, [0], [prompts[0][:-1]], max_new + 1)[0]
            lang = self.language_codes.get(first[len(prompts[0]) - 1]) if len(first) >= len(prompts[0]) else None
            if lang is not None:
                prompts = [prompt[:-1] + [first[len(prompt) - 1]] for prompt in prompts]
                out, rows = [first], rows[1:]
        if rows:
            out += self._generate(inputs, rows, [prompts[i] for i in rows], max_new)
        if chunks is not None:
            text = self.cohere_processor.decode(out, skip_special_tokens=True, audio_chunk_index=chunks)
        else:
            text = self.cohere_processor.decode(out[0], skip_special_tokens=True)
        if isinstance(text, list):
            text = text[0]
        return text.strip(), (lang or "auto")

    def _generate(self, inputs, rows: list[int], prompts: list[list[int]], max_new: int) -> list[list[int]]:
        """Greedy decoding of the chunks `rows` after their `prompts` (one length) on transformers' own code: each row prompt first."""
        batch = {k: v[rows].to(self.device, dtype=torch.bfloat16) if v.is_floating_point() else v[rows].to(self.device)
                 for k, v in inputs.items()}
        ids = torch.tensor(prompts, device=self.device)
        return self.cohere.generate(**batch, decoder_input_ids=ids, max_new_tokens=max_new).tolist()

    @torch.inference_mode()
    def detect(self, audio: np.ndarray) -> dict[str, float]:
        """Cohere's languages with their probabilities on the first 30 s of `audio`: one decoder step
        after the prompt without its language token, where Transcribe 2 predicts that token. Serves the
        `detect` request of Mac builds from before Transcribe 2 (they sent it to Whisper Turbo)."""
        inputs = self.cohere_processor.apply_transcription_request(audio[: 30 * RATE], language=None, transcript_mode="clean")
        inputs.pop("audio_chunk_index", None)
        inputs = inputs.to(self.device, dtype=torch.bfloat16)
        prompt = inputs.pop("decoder_input_ids")[:, :-1]  # without <|unklang|>
        logits = self.cohere(**inputs, decoder_input_ids=prompt).logits[0, -1].float()
        probabilities = logits[self.language_ids].softmax(-1).tolist()
        return dict(zip(COHERE_LANGUAGES, probabilities))

    @property
    def language_ids(self) -> list[int]:
        tokenizer = self.cohere_processor.tokenizer
        return [tokenizer.convert_tokens_to_ids(f"<|{code}|>") for code in COHERE_LANGUAGES]

    @functools.cached_property
    def language_codes(self) -> dict[int, str]:
        """Cohere's language token ids to their codes."""
        return dict(zip(self.language_ids, COHERE_LANGUAGES))


def download() -> None:
    """Fetches the pinned files (the first start; later starts find them in HF_HOME)."""
    from huggingface_hub import snapshot_download
    for pin in ([COHERE] if SPEECH else []) + decision_models():
        log(f"checking {pin.repo}@{pin.revision[:8]}")
        snapshot_download(pin.repo, revision=pin.revision, ignore_patterns=["*.bin", "*.msgpack", "*.h5", "*.onnx", "assets/*", "demo/*"],
                          token=os.environ.get("HF_TOKEN") or False)
