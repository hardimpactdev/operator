"""Gemma 4 E2B text inference with fixed key/value buffers on CUDA.

- Every state is a key/value slot indexed by the token's absolute position; no recurrent state.
  A rejected draft therefore needs no rollback and no second pass: stale slots lie past the
  query's position, the mask hides them, and the next pass writes over them.
- Layers 0..first_shared-1 own keys and values. Layers from first_shared on read the keys and
  values of the last owning layer of their type (transformers' kv_sharing_modes).
- Two masks: full attention sees slots <= position; sliding attention also needs
  slot > position - sliding_window.
- A prefix needs only the owning layers (`kv_only`); `run` sends only the last position through
  the sharing layers.
- `tail` is a rewrite's pass: the rest of the prompt and a draft go through the owning layers
  together, and only the positions whose next token is read (the draft's, at most 129) go on
  through the sharing layers and the output layer. One pass replaces a key/value pass per 64
  prompt tokens plus a verify pass. The sliding layers read only the 512-position window before
  the pass, gathered, instead of the whole bucket.
- `pick` is `run` for a constrained choice: the same passes, but the output layer's rows of the
  allowed tokens only (the whole layer is 262,144 rows, 0.8 GB read per pass). The logits are
  the whole layer's own for those tokens.
- Every graph is captured in `capture` during warm-up. A call never captures: a shape without a
  graph runs the same code without one (`eager_runs` counts them; none is expected).
"""
from __future__ import annotations

import torch
import torch.nn.functional as F
from transformers.models.gemma4.modeling_gemma4 import apply_rotary_pos_emb

from .fusion import fused

KV_SLOTS = (512, 1024, 1536)
PREFILL = (64, 32, 16, 8, 4, 2, 1)  # key/value-only graph sizes for inputs longer than max_graph_tokens
VERIFY_BUCKETS = (2, 4, 8, 16, 33)
# A pass through the 35 layers costs about 15 ms whatever its size (some 3,300 kernel launches),
# and its CUDA graph holds about 10 MB on the card (outside PyTorch's own count). So the `tail`
# passes come in few sizes, rounded up generously: 11 graphs.
TAIL_TOKENS = (32, 128, 512)       # tokens per `tail` pass
TAIL_KEEP = (1, 17, 33, 65, 129)   # positions per pass whose next token is read
HEAD_ROWS = 33   # positions per product with the output layer (17 MB of logits each)
PICK = 16        # allowed tokens per `pick`


class GraphedGemma4:
    def __init__(self, model, max_tokens: int = 2048, max_graph_tokens: int = 9, max_verify: int = 33,
                 gather: bool = True, compile: bool = False):
        text = model.model.language_model
        c = text.config
        self.text, self.config = text, c
        self.embed, self.layers, self.norm, self.rotary = text.embed_tokens, text.layers, text.norm, text.rotary_emb
        self.lm_head = model.lm_head
        self.softcap = c.final_logit_softcapping
        self.vocab_size = self.lm_head.weight.shape[0]
        self.window = c.sliding_window
        self.kinds = list(c.layer_types)
        self.first_shared = c.num_hidden_layers - c.num_kv_shared_layers
        modes = c.kv_sharing_modes
        producer: dict[str, int] = {}
        self.source: dict[int, int] = {}
        for i, kind in enumerate(self.kinds):
            if modes[i] == "reuse":
                self.source[i] = producer[kind]
            else:
                self.source[i] = i
                producer[kind] = i
        self.max_tokens, self.max_graph_tokens, self.max_verify = max_tokens, max_graph_tokens, max_verify
        device, dtype = self.lm_head.weight.device, self.lm_head.weight.dtype
        self.device = device
        self.keys, self.values = {}, {}
        for i, layer in enumerate(self.layers):
            if self.source[i] != i:
                continue
            attn = layer.self_attn
            heads = attn.k_proj.out_features // attn.head_dim
            self.keys[i] = torch.zeros(1, heads, max_tokens, attn.head_dim, device=device, dtype=dtype)
            self.values[i] = torch.zeros_like(self.keys[i])
        self.slots = torch.arange(max_tokens, device=device)
        self.kv_slots = tuple(n for n in KV_SLOTS if n < max_tokens) + (max_tokens,)
        longest = max(max_graph_tokens, max_verify, *PREFILL, *TAIL_TOKENS)
        self.ids = torch.zeros(longest, dtype=torch.long, device=device)
        self.start = torch.zeros((), dtype=torch.long, device=device)
        self.logits = torch.zeros(1, self.vocab_size, device=device, dtype=dtype)
        self.choices = torch.zeros(max(max_verify, TAIL_KEEP[-1]), dtype=torch.long, device=device)
        # `tail` and `pick`: the first read position in the pass, the gap of the two best logits per
        # read position, and the allowed tokens with their logits.
        self.rel = torch.zeros((), dtype=torch.long, device=device)
        self.gaps = torch.zeros(TAIL_KEEP[-1], dtype=torch.float32, device=device)
        self.allowed = torch.zeros(PICK, dtype=torch.long, device=device)
        self.picked = torch.zeros(PICK, dtype=dtype, device=device)
        # Sliding layers of a `tail` pass read the gathered window (off: the whole bucket, for tests).
        self.gather = gather
        self.graphs: dict[tuple, torch.cuda.CUDAGraph] = {}
        self.pool = None
        self.prefixes: dict[str, tuple[int, dict, dict]] = {}
        self.active: str | None = None
        self.replays = 0
        self.eager_runs = 0
        # The `tail` pass compiled before its graphs are captured (fusion.py).
        self.fused_tail = None
        if compile:
            tail = type(self)._tail.__wrapped__
            self.fused_tail = fused(lambda T, keep, S: tail(self, T, keep, S), "Gemma's one-pass rewrite")

    # MARK: Forward

    @torch.inference_mode()
    def _forward(self, ids: torch.Tensor, start: torch.Tensor, mode: str = "last", slots: int | None = None):
        """mode "last": the last token's logits [1, V]; "every": all [T, V]; "kv": keys and values
        only; "pick": the last token's logits of the tokens `allowed`, [1, PICK]."""
        T = ids.shape[0]
        S = slots or self.max_tokens
        positions = start + self.slots[:T]
        x = self.embed(ids)[None]
        per_layer = None
        if self.text.hidden_size_per_layer_input:
            per_layer = self.text.project_per_layer_inputs(x, self.text.get_per_layer_inputs(ids[None]))
        rope = {kind: self.rotary(x, positions[None], kind) for kind in set(self.kinds)}
        seen = self.slots[None, :S] <= positions[:, None]
        masks = {"full_attention": seen,
                 "sliding_attention": seen & (self.slots[None, :S] > positions[:, None] - self.window)}
        for i, layer in enumerate(self.layers):
            if i == self.first_shared:
                if mode == "kv":
                    return None
                keep = T if mode == "every" else 1
                if keep < T:
                    # The sharing layers write no state: only the positions whose logits are read go on.
                    x = x[:, -keep:]
                    per_layer = per_layer[:, -keep:] if per_layer is not None else None
                    rope = {k: (cos[:, -keep:], sin[:, -keep:]) for k, (cos, sin) in rope.items()}
                    masks = {k: m[-keep:] for k, m in masks.items()}
            kind = self.kinds[i]
            cos, sin = rope[kind]
            residual = x
            h = self._attention(layer.self_attn, layer.input_layernorm(x), i, positions, cos, sin, masks[kind])
            x = residual + layer.post_attention_layernorm(h)
            residual = x
            h = layer.post_feedforward_layernorm(layer.mlp(layer.pre_feedforward_layernorm(x)))
            x = residual + h
            if per_layer is not None:
                residual = x
                h = layer.act_fn(layer.per_layer_input_gate(x)) * per_layer[:, :, i, :]
                x = residual + layer.post_per_layer_input_norm(layer.per_layer_projection(h))
            x = x * layer.layer_scalar
        if mode == "pick":
            weight = self.lm_head.weight.index_select(0, self.allowed)
            bias = None if self.lm_head.bias is None else self.lm_head.bias.index_select(0, self.allowed)
            logits = F.linear(self.norm(x), weight, bias)[0]
        else:
            logits = self.lm_head(self.norm(x))[0]
        if self.softcap is not None:
            logits = torch.tanh(logits / self.softcap) * self.softcap
        return logits

    def _attention(self, attn, h, i, positions, cos, sin, mask):
        T, D = h.shape[1], attn.head_dim
        q = attn.q_norm(attn.q_proj(h).view(1, T, -1, D))
        q = apply_rotary_pos_emb(q, cos, sin, unsqueeze_dim=2).transpose(1, 2)
        source = self.source[i]
        if source == i:
            k = attn.k_norm(attn.k_proj(h).view(1, T, -1, D))
            k = apply_rotary_pos_emb(k, cos, sin, unsqueeze_dim=2).transpose(1, 2)
            v = attn.v_norm(attn.v_proj(h).view(1, T, -1, D)).transpose(1, 2)
            self.keys[i].index_copy_(2, positions, k)
            self.values[i].index_copy_(2, positions, v)
        K, V = self.keys[source], self.values[source]
        kv_heads, S = K.shape[1], mask.shape[-1]
        groups = q.shape[1] // kv_heads
        # Grouped-query attention as plain attention: the query heads of a key/value head are rows
        # of one longer query; the mask repeats per head.
        q = q.reshape(1, kv_heads, groups * T, D)
        out = F.scaled_dot_product_attention(q, K[:, :, :S], V[:, :, :S], attn_mask=mask.repeat(groups, 1)[None, None], scale=attn.scaling)
        out = out.reshape(1, kv_heads * groups, T, D).transpose(1, 2).reshape(1, T, -1)
        return attn.o_proj(out)

    @torch.inference_mode()
    def _tail(self, T: int, keep: int, S: int) -> None:
        """`ids[:T]` at positions start...: all through the owning layers (their keys and values
        are written), then positions [rel, rel + keep) of the pass through the sharing layers:
        the greedy token after each read position goes to `choices`, its gap to `gaps`."""
        ids = self.ids[:T]
        positions = self.start + self.slots[:T]
        x = self.embed(ids)[None]
        per_layer = None
        if self.text.hidden_size_per_layer_input:
            per_layer = self.text.project_per_layer_inputs(x, self.text.get_per_layer_inputs(ids[None]))
        rope = {kind: self.rotary(x, positions[None], kind) for kind in set(self.kinds)}
        seen = self.slots[None, :S] <= positions[:, None]
        window = self.window + T
        gathered = self.gather and S > window
        index = None
        if gathered:
            # A sliding query at p reads (p - window, p]: every query's slots lie in the `window`
            # positions before the pass and the pass itself. Slots before 0 are masked.
            raw = self.start - self.window + self.slots[:window]
            index = raw.clamp(min=0)
            sliding = (raw[None] >= 0) & (raw[None] <= positions[:, None]) & (raw[None] > positions[:, None] - self.window)
        else:
            sliding = seen & (self.slots[None, :S] > positions[:, None] - self.window)
        masks = {"full_attention": seen, "sliding_attention": sliding}
        near: dict[int, tuple[torch.Tensor, torch.Tensor]] = {}
        for i, layer in enumerate(self.layers):
            if i == self.first_shared:
                # The sharing layers write no state: only the positions whose logits are read go on.
                select = self.rel + self.slots[:keep]
                x = x.index_select(1, select)
                per_layer = per_layer.index_select(1, select) if per_layer is not None else None
                rope = {k: (cos.index_select(1, select), sin.index_select(1, select)) for k, (cos, sin) in rope.items()}
                masks = {k: m.index_select(0, select) for k, m in masks.items()}
            kind = self.kinds[i]
            cos, sin = rope[kind]
            attn = layer.self_attn
            h = layer.input_layernorm(x)
            Tq, D = h.shape[1], attn.head_dim
            q = attn.q_norm(attn.q_proj(h).view(1, Tq, -1, D))
            q = apply_rotary_pos_emb(q, cos, sin, unsqueeze_dim=2).transpose(1, 2)
            source = self.source[i]
            if source == i:
                k = attn.k_norm(attn.k_proj(h).view(1, Tq, -1, D))
                k = apply_rotary_pos_emb(k, cos, sin, unsqueeze_dim=2).transpose(1, 2)
                v = attn.v_norm(attn.v_proj(h).view(1, Tq, -1, D)).transpose(1, 2)
                self.keys[i].index_copy_(2, positions, k)
                self.values[i].index_copy_(2, positions, v)
            if gathered and kind == "sliding_attention":
                if source not in near:  # after this pass's keys and values are in
                    near[source] = (self.keys[source].index_select(2, index), self.values[source].index_select(2, index))
                K, V = near[source]
            else:
                K, V = self.keys[source][:, :, :S], self.values[source][:, :, :S]
            mask = masks[kind]
            kv_heads = K.shape[1]
            groups = q.shape[1] // kv_heads
            q = q.reshape(1, kv_heads, groups * Tq, D)
            mask = mask.repeat(groups, 1)[None, None]
            out = F.scaled_dot_product_attention(q, K, V, attn_mask=mask, scale=attn.scaling)
            out = out.reshape(1, kv_heads * groups, Tq, D).transpose(1, 2).reshape(1, Tq, -1)
            x = x + layer.post_attention_layernorm(attn.o_proj(out))
            x = x + layer.post_feedforward_layernorm(layer.mlp(layer.pre_feedforward_layernorm(x)))
            if per_layer is not None:
                h = layer.act_fn(layer.per_layer_input_gate(x)) * per_layer[:, :, i, :]
                x = x + layer.post_per_layer_input_norm(layer.per_layer_projection(h))
            x = x * layer.layer_scalar
        x = self.norm(x)[0]
        for at in range(0, keep, HEAD_ROWS):
            logits = self.lm_head(x[at : at + HEAD_ROWS])
            if self.softcap is not None:
                logits = torch.tanh(logits / self.softcap) * self.softcap
            rows = logits.shape[0]
            choice = logits.argmax(-1)
            best = logits.gather(-1, choice[:, None])
            second = logits.scatter(-1, choice[:, None], float("-inf")).amax(-1, keepdim=True)
            self.choices[at : at + rows].copy_(choice)
            self.gaps[at : at + rows].copy_((best.float() - second.float())[:, 0])

    # MARK: Graphs

    def bucket(self, T: int, start: int) -> int:
        return next(n for n in self.kv_slots if start + T <= n)

    def _run_into(self, mode: str, T: int, n: int) -> None:
        out = self._forward(self.ids[:T], self.start, mode, n)
        if mode == "last":
            self.logits.copy_(out)
        elif mode == "pick":
            self.picked.copy_(out[0])
        elif mode == "every":
            choice = out.argmax(-1)
            second = out.scatter(-1, choice[:, None], float("-inf")).amax(-1)
            self.choices[:T].copy_(choice)
            self.gaps[:T].copy_(out.gather(-1, choice[:, None])[:, 0].float() - second.float())

    def capture(self, lengths, every: bool = False, slots: int | None = None, mode: str | None = None) -> None:
        """Warm-up only: the runs write scratch positions at each bucket's end."""
        mode = mode or ("every" if every else "last")
        self._capture([(mode, T, n) for T in lengths for n in ((slots,) if slots else self.kv_slots)])

    def capture_tails(self) -> None:
        """Every `tail` and `pick` graph. A `tail` pass's full-attention layers read all slots."""
        self._capture([("tail", T, keep, self.max_tokens) for T in TAIL_TOKENS for keep in TAIL_KEEP if keep <= T])
        self.capture(range(1, self.max_graph_tokens + 1), mode="pick")

    def _run_key(self, key: tuple) -> None:
        if key[0] == "tail":
            (self.fused_tail or self._tail)(*key[1:])
        else:
            self._run_into(*key)

    def _capture(self, keys: list[tuple]) -> None:
        stream = torch.cuda.Stream()
        stream.wait_stream(torch.cuda.current_stream())
        with torch.cuda.stream(stream):
            for key in keys:
                if key in self.graphs:
                    continue
                T, n = key[1], key[-1]
                # Scratch positions at the bucket's end; a prefix is restored by `begin`.
                self.start.fill_(n - T)
                self.rel.fill_(T - key[2] if len(key) == 4 else 0)
                for _ in range(2):
                    self._run_key(key)
                graph = torch.cuda.CUDAGraph()
                with torch.cuda.graph(graph, pool=self.pool, stream=stream):
                    self._run_key(key)
                self.pool = graph.pool()
                self.graphs[key] = graph
        torch.cuda.current_stream().wait_stream(stream)
        self.active = None

    def _check(self, ids: list[int], start: int) -> int:
        T = len(ids)
        if type(start) is not int or start < 0 or T < 1:
            raise ValueError("start must be a nonnegative position and ids nonempty")
        if start + T > self.max_tokens:
            raise ValueError(f"the call needs {start + T} positions, the buffers hold {self.max_tokens}")
        if any(type(i) is not int or not 0 <= i < self.vocab_size for i in ids):
            raise ValueError("token ids out of range")
        return T

    def _replay(self, mode: str, ids: list[int], start: int) -> None:
        T = len(ids)
        n = self.bucket(T, start)
        self.ids[:T].copy_(torch.tensor(ids), non_blocking=True)
        self.start.fill_(start)
        if (mode, T, n) not in self.graphs:
            # Never capture new CUDA graphs during live requests (unbounded VRAM + ~80 ms stall).
            self.eager_runs += 1
            self._run_into(mode, T, n)
            return
        self.graphs[mode, T, n].replay()
        self.replays += 1

    def _verify_bucket(self, T: int, start: int) -> int | None:
        for b in VERIFY_BUCKETS:
            if b >= T and b <= self.max_verify and start + b <= self.max_tokens:
                return b
        return None

    def run(self, ids: list[int], start: int) -> torch.Tensor:
        """`ids` at positions start...: the last token's logits [1, V]. Long inputs go through
        key/value-only graphs in chunks first, so no call runs Python per layer."""
        self._check(ids, start)
        while len(ids) > self.max_graph_tokens:
            size = next(s for s in PREFILL if s < len(ids))
            self._replay("kv", ids[:size], start)
            ids, start = ids[size:], start + size
        self._replay("last", ids, start)
        return self.logits

    def prefill(self, ids: list[int], start: int) -> None:
        """`ids` at positions start... through the owning layers only (keys and values)."""
        self._check(ids, start)
        while ids:
            size = next(s for s in PREFILL if s <= len(ids))
            self._replay("kv", ids[:size], start)
            ids, start = ids[size:], start + size

    def verify_ids(self, ids: list[int], start: int) -> list[int]:
        """Every position's greedy token, chosen on the GPU (`gaps[:T]` has each one's gap)."""
        T = self._check(ids, start)
        b = self._verify_bucket(T, start)
        if b is not None and b > T:
            ids = ids + [0] * (b - T)
        self._replay("every", ids, start)
        return self.choices[:T].tolist()

    def _tail_shape(self, T: int, keep: int, start: int) -> tuple[int, int, int] | None:
        """The (tokens, read positions, key/value slots) of the pass for `T` tokens whose last
        `keep` are read; None when no pass holds them."""
        read = next((k for k in TAIL_KEEP if k >= keep), None)
        if read is None:
            return None
        # Padding goes after the tokens, so the read positions end at T - keep + read.
        size = next((t for t in TAIL_TOKENS if t >= T - keep + read), None)
        if size is None or start + size > self.max_tokens:
            return None
        return size, read, self.max_tokens

    def _tail_replay(self, kind: str, ids: list[int], start: int, keep: int, shape: tuple[int, int, int]) -> None:
        size, read, n = shape
        self.ids[:size].copy_(torch.tensor(ids + [0] * (size - len(ids))), non_blocking=True)
        self.start.fill_(start)
        self.rel.fill_(len(ids) - keep)
        graph = self.graphs.get((kind, size, read, n))
        if graph is None:
            self.eager_runs += 1
            self._tail(size, read, n)
            return
        graph.replay()
        self.replays += 1

    def tail(self, ids: list[int], start: int, keep: int) -> tuple[list[int], list[float]] | None:
        """`ids` at positions start... in one pass: the greedy token after each of the last `keep`
        positions and the gap of its two best logits. None when no pass holds the call (the caller
        uses `run` or `tail_ids`)."""
        T = self._check(ids, start)
        shape = self._tail_shape(T, keep, start) if 1 <= keep <= T else None
        if shape is None:
            return None
        self._tail_replay("tail", ids, start, keep, shape)
        return self.choices[:keep].tolist(), self.gaps[:keep].tolist()

    def pick(self, ids: list[int], start: int, allowed: list[int]) -> torch.Tensor | None:
        """`run`, with the output layer's rows of the tokens `allowed` only: their logits after the
        last of `ids`, [len(allowed)]. None for more than PICK tokens (the caller uses `run`)."""
        self._check(ids, start)
        if not 1 <= len(allowed) <= PICK or any(type(i) is not int or not 0 <= i < self.vocab_size for i in allowed):
            return None
        self.allowed.copy_(torch.tensor(list(allowed) + [allowed[0]] * (PICK - len(allowed))), non_blocking=True)
        while len(ids) > self.max_graph_tokens:
            size = next(s for s in PREFILL if s < len(ids))
            self._replay("kv", ids[:size], start)
            ids, start = ids[size:], start + size
        self._replay("pick", ids, start)
        return self.picked[: len(allowed)]

    def tail_ids(self, ids: list[int], start: int, keep: int) -> list[int]:
        """Prefill prompt prefix via kv-only graphs, then verify the last `keep` positions in one pass."""
        self._check(ids, start)
        head = len(ids) - keep
        while head > 0:
            size = next(s for s in PREFILL if s <= head)
            self._replay("kv", ids[:size], start)
            ids, start, head = ids[size:], start + size, head - size
        return self.verify_ids(ids, start)

    # MARK: Prefixes

    @torch.inference_mode()
    def add_prefix(self, digest: str, ids: list[int]) -> None:
        if digest in self.prefixes:
            return
        n = self._check(ids, 0)
        self._forward(torch.tensor(ids, device=self.device), torch.tensor(0, device=self.device), "kv")
        keys = {i: t[:, :, :n].clone() for i, t in self.keys.items()}
        values = {i: t[:, :, :n].clone() for i, t in self.values.items()}
        self.prefixes[digest] = (n, keys, values)
        self.active = digest

    def begin(self, digest: str) -> int:
        n, keys, values = self.prefixes[digest]
        if self.active != digest:
            for i, t in keys.items():
                self.keys[i][:, :, :n].copy_(t)
                self.values[i][:, :, :n].copy_(values[i])
            self.active = digest
        return n

    def forget(self, digest: str) -> None:
        self.prefixes.pop(digest, None)
        if self.active == digest:
            self.active = None
