"""Cohere Transcribe's greedy decoding as CUDA graphs.

Encoder: one chunk's mel features are padded (with their mask) to the next of `ENCODER_FRAMES` and
one graph per length runs the encoder and the decoder's cross-attention projections into fixed
buffers. Padding leaves the real frames' output as it was, within bf16 rounding (transformers'
own batched chunks are padded the same way). Each chunk runs in the smallest bucket that holds its
own frames. The top bucket is 3520 frames: a 35 s chunk has 3,501, and the 3584-frame encoder is a
third slower (its 448 positions fall on a slower attention kernel).

Decoder (8 layers): fixed buffers for its keys and values per position, the encoder's keys and
values, the tokens so far, and the position as a device tensor. A step graph embeds the token at
the position, picks the next token by argmax on the GPU, writes it after the position and moves
the position on; greedy decoding is that graph replayed, with the end token checked every
`check` steps. Attention reads only as many slots as the call needs: step graphs exist per
(token slots, frame slots) size, and decoding moves to the next size when the transcript grows.

With a draft (the tokens of an earlier pass over a shorter recording), a verify graph runs the
known tokens and the drafted ones in one pass and gives every position's greedy token. Drafted
tokens are kept while they are that token, so a draft that holds costs one pass instead of one
per token. A verify pass and a step compute the same sums in another order, so two logits that are
equal or nearly equal can come out in the other order (about 1 step in 550 has two equal best
logits in bf16, and 1 in 60 a gap under 0.5). The tie guard covers that: every graph also writes
the gap between its two best logits, and where a verify pass's gap is under `TIE_GAP` the step
graphs decide, replayed from the last position they decided (`_serial`), so that token and every
one before it are the ones plain step decoding gives.

Every graph is captured in `warm_up`. A call never captures: a shape without a graph runs the
same code without one (`eager_runs` counts them; none is expected).
"""
from __future__ import annotations

import torch
import torch.nn.functional as F
from transformers.models.cohere_asr_v2.modeling_cohere_asr_v2 import apply_rotary_pos_emb

from .common import Draft

EOS = 3
ENCODER_FRAMES = (256, 512, 1024, 2048, 3520)  # mel frames (100 per second); a 35 s chunk has 3,501
TOKEN_SLOTS = (64, 128, 256, 512)
VERIFY_TOKENS = (8, 16, 32, 64, 128, 256, 512)  # tokens per verify pass
SUBSAMPLING = 8
# bf16 logits near 20 are 0.125 apart, and passes of different shapes differ by a step or two.
TIE_GAP = 0.5


class GraphedCohere:
    def __init__(self, model, check: int = 2, tie_gap: float = TIE_GAP):
        self.decoder = model.model.decoder
        self.encoder = model.model.encoder
        self.projector = model.model.multi_modal_projector
        self.proj_out = model.proj_out
        attn = self.decoder.layers[0].self_attn
        cross_attn = self.decoder.layers[0].encoder_attn
        self.head_dim = attn.head_dim
        kv_heads = attn.k_proj.out_features // attn.head_dim
        cross_kv_heads = cross_attn.k_proj.out_features // cross_attn.head_dim
        device, dtype = self.proj_out.weight.device, self.proj_out.weight.dtype
        self.device, self.dtype, self.check, self.tie_gap = device, dtype, check, tie_gap
        max_tokens, max_frames = TOKEN_SLOTS[-1], ENCODER_FRAMES[-1] // SUBSAMPLING
        self.max_tokens, self.max_frames = max_tokens, max_frames
        n = len(self.decoder.layers)
        self.keys = [torch.zeros(1, kv_heads, max_tokens, attn.head_dim, device=device, dtype=dtype) for _ in range(n)]
        self.values = [torch.zeros_like(t) for t in self.keys]
        self.cross_keys = [torch.zeros(1, cross_kv_heads, max_frames, cross_attn.head_dim, device=device, dtype=dtype) for _ in range(n)]
        self.cross_values = [torch.zeros_like(t) for t in self.cross_keys]
        # Indexed by token position: `tokens[j]` is the token at j, `choices[j]` and `gaps[j]` the
        # greedy token for j and the gap of its two best logits, from the pass that last gave them.
        self.tokens = torch.zeros(max_tokens + check + 1, dtype=torch.long, device=device)
        self.choices = torch.zeros_like(self.tokens)
        self.gaps = torch.zeros(max_tokens + check + 1, dtype=torch.float32, device=device)
        self.position = torch.zeros((), dtype=torch.long, device=device)
        self.frames = torch.zeros((), dtype=torch.long, device=device)
        self.slots = torch.arange(max_tokens, device=device)
        self.frame_slots = torch.arange(max_frames, device=device)
        n_mels = 128
        self.features = {b: torch.zeros(1, b, n_mels, device=device, dtype=dtype) for b in ENCODER_FRAMES}
        self.masks = {b: torch.zeros(1, b, dtype=torch.long, device=device) for b in ENCODER_FRAMES}
        self.graphs: dict[tuple, torch.cuda.CUDAGraph] = {}
        self.pool = None
        self.capturing = False
        # Counters since the server started (tests and benchmarks read them).
        self.eager_runs = 0   # passes without a captured graph
        self.passes = 0       # decoder passes of the last `generate`
        self.ties = 0         # positions the tie guard gave to the step graphs, last `generate`
        self.replayed = 0     # step passes the tie guard ran for them, last `generate`
        self.corrected = 0    # verified tokens the step graphs then changed (none is expected)
        self.serial = 0       # positions [0, serial) of the chunk have the step graphs' keys and values

    # MARK: Forward passes on the fixed buffers

    @torch.inference_mode()
    def _encode(self, b: int) -> None:
        out = self.encoder(self.features[b], attention_mask=self.masks[b])
        hidden = self.projector(out.last_hidden_state)
        S = hidden.shape[1]
        for i, layer in enumerate(self.decoder.layers):
            ca = layer.encoder_attn
            self.cross_keys[i][:, :, :S].copy_(ca.k_norm(ca.k_proj(hidden).view(1, S, -1, self.head_dim)).transpose(1, 2))
            self.cross_values[i][:, :, :S].copy_(ca.v_proj(hidden).view(1, S, -1, self.head_dim).transpose(1, 2))
        self.frames.copy_(out.attention_mask[0].sum())

    def _layers(self, T: int, token_slots: int, frame_slots: int) -> tuple[torch.Tensor, torch.Tensor]:
        """Tokens [position, position + T) through the decoder: their keys and values are written,
        and the hidden states [1, T, width] and the positions come back."""
        dec = self.decoder
        positions = self.position + self.slots[:T]
        ids = self.tokens.index_select(0, positions)
        x = dec.embed_tokens(ids)[None]
        cos, sin = dec.rotary_emb(x, positions[None])
        allowed = (self.slots[None, :token_slots] <= positions[:, None])[None, None]
        heard = (self.frame_slots[:frame_slots] < self.frames)[None, None, None, :]
        for i, layer in enumerate(dec.layers):
            residual = x
            h = layer.input_layernorm(x)
            sa = layer.self_attn
            q = sa.q_norm(sa.q_proj(h).view(1, T, -1, self.head_dim)).transpose(1, 2)
            k = sa.k_norm(sa.k_proj(h).view(1, T, -1, self.head_dim)).transpose(1, 2)
            v = sa.v_proj(h).view(1, T, -1, self.head_dim).transpose(1, 2)
            q, k = apply_rotary_pos_emb(q, k, cos, sin)
            self.keys[i].index_copy_(2, positions, k)
            self.values[i].index_copy_(2, positions, v)
            out = F.scaled_dot_product_attention(q, self.keys[i][:, :, :token_slots], self.values[i][:, :, :token_slots],
                                                 attn_mask=allowed, scale=sa.scaling, enable_gqa=True)
            x = residual + sa.o_proj(out.transpose(1, 2).reshape(1, T, -1))
            residual = x
            h = layer.post_attention_layernorm(x)
            ca = layer.encoder_attn
            q = ca.q_norm(ca.q_proj(h).view(1, T, -1, self.head_dim)).transpose(1, 2)
            out = F.scaled_dot_product_attention(q, self.cross_keys[i][:, :, :frame_slots], self.cross_values[i][:, :, :frame_slots],
                                                 attn_mask=heard, scale=ca.scaling, enable_gqa=True)
            x = residual + ca.o_proj(out.transpose(1, 2).reshape(1, T, -1))
            residual = x
            x = residual + layer.mlp(layer.final_layernorm(x))
        return x, positions

    @torch.inference_mode()
    def _decode(self, T: int, token_slots: int, frame_slots: int) -> None:
        """Tokens [position, position + T): the next token goes to position + T; position moves T on."""
        x, _ = self._layers(T, token_slots, frame_slots)
        logits = self.proj_out(self.decoder.norm(x[:, -1]))
        at = (self.position + T).view(1)
        best = logits.topk(2, dim=-1).values.float()
        self.gaps.index_copy_(0, at, best[:, 0] - best[:, 1])
        self.tokens.index_copy_(0, at, logits.argmax(-1))
        self.position.add_(T)

    @torch.inference_mode()
    def _verify(self, T: int, token_slots: int, frame_slots: int) -> None:
        """Tokens [position, position + T): the greedy token after each goes to `choices`, with its
        gap. The tokens and the position stay."""
        x, positions = self._layers(T, token_slots, frame_slots)
        logits = self.proj_out(self.decoder.norm(x[0]))
        best = logits.topk(2, dim=-1).values.float()
        self.gaps.index_copy_(0, positions + 1, best[:, 0] - best[:, 1])
        self.choices.index_copy_(0, positions + 1, logits.argmax(-1))

    # MARK: Graphs

    def _run(self, key: tuple) -> None:
        if key[0] == "encode":
            self._encode(key[1])
        elif key[0] == "decode":
            self._decode(*key[1:])
        else:
            self._verify(*key[1:])

    def _capture(self, key: tuple) -> None:
        """Only from `warm_up`: the warm-up runs write the buffers from position 0, which would
        overwrite a call's keys, values and tokens."""
        if key in self.graphs:
            return
        if not self.capturing:
            raise RuntimeError(f"no graph for {key}: graphs are captured in warm_up, never during a call")
        stream = torch.cuda.Stream()
        stream.wait_stream(torch.cuda.current_stream())
        with torch.cuda.stream(stream):
            for _ in range(2):
                self.position.zero_()
                self._run(key)
            graph = torch.cuda.CUDAGraph()
            self.position.zero_()
            with torch.cuda.graph(graph, pool=self.pool, stream=stream):
                self._run(key)
            self.pool = graph.pool()
        torch.cuda.current_stream().wait_stream(stream)
        self.graphs[key] = graph

    def _replay(self, key: tuple) -> None:
        graph = self.graphs.get(key)
        if graph is None:
            # The same pass without a graph: slower, and it reads and writes the same buffers.
            self.eager_runs += 1
            self._run(key)
            return
        graph.replay()

    def warm_up(self, prompt_lengths: tuple[int, ...]) -> None:
        """Captures every graph (a few seconds) so no call pays for a capture."""
        self.capturing = True
        try:
            for b in ENCODER_FRAMES:
                self.masks[b].zero_()
                self.masks[b][:, : b // 2].fill_(1)
                self._capture(("encode", b))
                for prompt_length in prompt_lengths:
                    self._capture(("decode", prompt_length, TOKEN_SLOTS[0], b // SUBSAMPLING))
                for slots in TOKEN_SLOTS:
                    self._capture(("decode", 1, slots, b // SUBSAMPLING))
            # A verify pass reads every frame slot (the mask hides the unheard ones), so its graphs
            # do not multiply by the encoder's buckets.
            for T in VERIFY_TOKENS:
                for slots in TOKEN_SLOTS:
                    if slots >= T:
                        self._capture(("verify", T, slots, self.max_frames))
        finally:
            self.capturing = False
        self.position.zero_()

    # MARK: Encoding

    @staticmethod
    def bucket(frames: int) -> int | None:
        """The smallest encoder bucket that holds `frames`; None when none does."""
        return next((b for b in ENCODER_FRAMES if b >= frames), None)

    @torch.inference_mode()
    def encode(self, features: torch.Tensor, mask: torch.Tensor | None) -> int:
        """One chunk (features [1, frames, mels], mask [1, frames]) into the cross-attention
        buffers. Returns the frame slots its decoder graphs read."""
        frames = features.shape[1]
        b = self.bucket(frames)
        if b is None:
            raise ValueError(f"{frames} mel frames; at most {ENCODER_FRAMES[-1]}")
        self.features[b].zero_()
        self.features[b][:, :frames].copy_(features)
        self.masks[b].zero_()
        if mask is not None:
            self.masks[b][:, :frames].copy_(mask)
        else:
            self.masks[b][:, :frames].fill_(1)
        self._replay(("encode", b))
        return b // SUBSAMPLING

    # MARK: Decoding

    @torch.inference_mode()
    def generate(self, features: torch.Tensor, mask: torch.Tensor | None, prompt: list[int], max_new: int,
                 draft: list[int] | None = None) -> list[int]:
        """Greedy decoding of one chunk (features [1, frames, mels]): the new tokens without the end
        token. `draft`: the new tokens of an earlier pass over the start of this chunk; the result
        is the same with any draft or none."""
        frame_slots = self.encode(features, mask)
        self.passes = self.ties = self.replayed = self.serial = 0
        max_new = min(max_new, self.max_tokens - len(prompt) - 1)
        if draft:
            return self._speculate(frame_slots, prompt, max_new, Draft(list(draft) + [EOS]))
        return self._steps(frame_slots, prompt, max_new)

    def _steps(self, frame_slots: int, prompt: list[int], max_new: int) -> list[int]:
        P = len(prompt)
        self.tokens[:P].copy_(torch.tensor(prompt), non_blocking=True)
        self.position.zero_()
        self._replay(("decode", P, TOKEN_SLOTS[0], frame_slots))
        self.passes += 1
        made = 1
        while True:
            # The first new token is at P; check the newest ones for the end token now and then.
            got = self.tokens[P : P + made].tolist()
            if EOS in got:
                return got[: got.index(EOS)]
            if made >= max_new:
                return got[:max_new]
            for _ in range(min(self.check, max_new - made)):
                # The next step writes position P + made; its slots must hold every position so far.
                slots = next(s for s in TOKEN_SLOTS if s > P + made)
                self._replay(("decode", 1, slots, frame_slots))
                self.passes += 1
                made += 1

    def _step(self, at: int, before: int, frame_slots: int) -> int:
        """The step graph's token for position `at`, after the token `before` at `at - 1` (the keys
        and values of the positions before that are in the buffers)."""
        self.tokens[at - 1].fill_(before)  # a rejected draft token may still be there
        self.position.fill_(at - 1)
        slots = next(s for s in TOKEN_SLOTS if s > at)
        self._replay(("decode", 1, slots, frame_slots))
        self.passes += 1
        return int(self.tokens[at])

    def _serial(self, at: int, known: list[int], P: int, frame_slots: int) -> list[int]:
        """The tokens of positions [P, at] exactly as `_steps` decodes them: the step graphs run
        from the first position they have not decided yet, each on the token the one before chose
        (`known`: the tokens of positions [0, at) so far; P: the prompt's length). After it, the
        keys and values of [0, at) are the step graphs' own, and `self.serial` is `at`."""
        done = self.serial
        if done == 0:
            self.tokens[:P].copy_(torch.tensor(known[:P]), non_blocking=True)
            self.position.zero_()
            self._replay(("decode", P, TOKEN_SLOTS[0], frame_slots))
            first, done = P, P  # the prompt's graph decided position P
            self.passes += 1
        else:
            # Position `done` was decided by the last call; its token may have been written over.
            self.tokens[done].fill_(known[done])
            self.position.fill_(done)
            first = done + 1
        for position in range(done, at):
            self._replay(("decode", 1, next(s for s in TOKEN_SLOTS if s > position + 1), frame_slots))
        self.passes += at - done
        self.replayed += at - done
        self.serial = at
        return known[P:first] + self.tokens[first : at + 1].tolist()

    def _speculate(self, frame_slots: int, prompt: list[int], max_new: int, draft: Draft) -> list[int]:
        P = len(prompt)
        seq = list(prompt)  # the prompt and the new tokens so far
        fed = 0             # positions [0, fed) have their keys and values
        while True:
            if len(seq) - P >= max_new:
                return seq[P : P + max_new]
            pending = seq[fed:]
            # The token for position P + max_new is never asked for, as in `_steps`.
            guess = draft.next(seq[P:], max_new - (len(seq) - P) - 1)
            size = None
            while guess:
                size = next((v for v in VERIFY_TOKENS if v >= len(pending) + len(guess) and fed + v <= self.max_tokens), None)
                if size is not None:
                    break
                guess = guess[: len(guess) // 2]  # near the buffers' end: a shorter pass
            if not guess:
                # Nothing to verify: one step. It is `_steps`' own when every position before it
                # has the step graphs' keys and values; else its gap is checked like a verified one.
                at = len(seq)
                if fed == 0 or self.serial == at - 1:
                    token = self._serial(at, seq, P, frame_slots)[-1]
                else:
                    token = self._step(at, seq[-1], frame_slots)
                    if float(self.gaps[at]) < self.tie_gap:
                        self.ties += 1
                        serial = self._serial(at, seq, P, frame_slots)
                        if EOS in serial:
                            return serial[: serial.index(EOS)]
                        if serial[:-1] != seq[P:]:
                            self.corrected += 1
                            seq = prompt + serial[:-1]
                        token = serial[-1]
                fed = len(seq)
                if token == EOS:
                    return seq[P:]
                seq.append(token)
                continue
            window = pending + guess
            self.tokens[fed : fed + size].copy_(torch.tensor(window + [0] * (size - len(window))), non_blocking=True)
            self.position.fill_(fed)
            slots = next(s for s in TOKEN_SLOTS if s >= fed + size)
            self._replay(("verify", size, slots, self.max_frames))
            self.passes += 1
            first = len(seq)  # the position of the first drafted token
            choices = self.choices[first : first + len(guess) + 1].tolist()
            gaps = self.gaps[first : first + len(guess) + 1].tolist()
            k = 0
            while True:
                token = choices[k]
                if gaps[k] < self.tie_gap:
                    # Too close for a pass of another shape to call. The step graphs decide, from
                    # the last position they decided: the tokens are then `_steps`' own to here.
                    self.ties += 1
                    known = seq + guess[:k]
                    serial = self._serial(first + k, known, P, frame_slots)
                    if EOS in serial:
                        return serial[: serial.index(EOS)]
                    if serial[:-1] != known[P:]:
                        # A verified token was not the step graphs' (a gap over `tie_gap` that
                        # still turned): keep the step graphs' tokens and draft on from them.
                        self.corrected += 1
                        seq, guess, k = prompt + serial[:-1], [], 0
                    token = serial[-1]
                if token == EOS:
                    return seq[P:] + guess[:k]
                if k == len(guess) or token != guess[k]:
                    break
                k += 1
            seq += guess[:k]
            fed = len(seq)
            seq.append(token)
