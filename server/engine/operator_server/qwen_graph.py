"""Qwen3.5's forward pass for Operator's decisions, replayed as CUDA graphs.

transformers' forward decides in Python from cache lengths and grows its cache by allocating, so
it cannot be captured. This one reuses the model's own modules and weights but keeps every state
in fixed buffers (the full-attention layers' keys and values, the linear-attention layers' conv
and recurrent states) and takes positions as a device tensor. One graph per input length (1 to
`max_graph_tokens`) then serves any start position: a decision's first pass (the user turn) and
each further item (a digit and its forced tokens) become one graph replay each, instead of about
2,300 kernel launches from Python. Longer inputs (the fixed prefix) run the same code eagerly.

Only the last token's logits are computed (a decision reads one position), except in the verify
graphs (2 to `max_verify` tokens), which return every position's logits for the rewrite's
speculative decoding (`snapshot`/`rollback` undo a window's linear-layer states).

Speed: inputs of up to `max_verify` tokens (each decoded token, verify windows, decision items)
have a graph per key/value bucket (`KV_SLOTS`), attending over the first 512/1024/2048 slots
rather than all of them. Full attention folds the query heads that share a key/value head into
the query length, so SDPA runs its memory-efficient kernel with the mask (with `enable_gqa` and a
mask it fell back to the math path: ~390 us per layer and token on gpuhost). One token runs the
linear layers' single-step kernels (fla's `causal_conv1d_update`, `fused_recurrent_gated_delta_rule`,
as transformers decodes); longer inputs the chunked ones.
"""
from __future__ import annotations

import torch
import torch.nn.functional as F
from fla.modules.conv.triton.ops import causal_conv1d_update
from fla.ops.gated_delta_rule import chunk_gated_delta_rule, fused_recurrent_gated_delta_rule


from .token_validation import token_ids, positions

# Key/value buckets for short inputs: a graph attends over the first slots up to the bucket that
# holds its last position (the buffers' length is always the last bucket).
KV_SLOTS = (512, 1024)


class GraphedQwen:
    def __init__(self, model, max_tokens: int = 2048, max_graph_tokens: int = 192, max_verify: int = 9):
        text = getattr(model.model, "language_model", model.model)
        self.config = text.config
        self.embed = text.embed_tokens
        self.vocab_size = self.embed.weight.shape[0]
        self.layers = text.layers
        self.norm = text.norm
        self.rotary = text.rotary_emb
        self.lm_head = model.lm_head
        self.max_tokens = max_tokens
        self.max_graph_tokens = max_graph_tokens
        device, dtype = self.embed.weight.device, self.embed.weight.dtype
        self.device = device
        c = self.config
        self.kinds = c.layer_types
        kv_heads, head_dim = c.num_key_value_heads, c.head_dim
        conv_dim = c.linear_key_head_dim * c.linear_num_key_heads * 2 + c.linear_value_head_dim * c.linear_num_value_heads
        # Working state: keys/values for every position (the prefix stays in place), and the
        # linear layers' states after the last token (the conv state holds the last
        # `linear_conv_kernel_dim` inputs, the width fla's single-step kernel keeps).
        self.keys = {i: torch.zeros(1, kv_heads, max_tokens, head_dim, device=device, dtype=dtype) for i, k in enumerate(self.kinds) if k == "full_attention"}
        self.values = {i: torch.zeros_like(t) for i, t in self.keys.items()}
        self.conv = {i: torch.zeros(1, conv_dim, c.linear_conv_kernel_dim, device=device, dtype=dtype) for i, k in enumerate(self.kinds) if k == "linear_attention"}
        self.recurrent = {i: torch.zeros(1, c.linear_num_value_heads, c.linear_key_head_dim, c.linear_value_head_dim, device=device, dtype=torch.float32)
                          for i, k in enumerate(self.kinds) if k == "linear_attention"}
        self.slots = torch.arange(max_tokens, device=device)
        self.kv_slots = tuple(n for n in KV_SLOTS if n < max_tokens) + (max_tokens,)
        # Graph inputs and output.
        self.ids = torch.zeros(max_graph_tokens, dtype=torch.long, device=device)
        self.start = torch.zeros((), dtype=torch.long, device=device)
        self.logits = torch.zeros(1, c.vocab_size, device=device, dtype=dtype)
        # Graphs by (input length, key/value slots).
        self.graphs: dict[tuple[int, int], torch.cuda.CUDAGraph] = {}
        self.pool = None
        # Verify graphs: every position's logits for a window of 2…max_verify tokens.
        self.max_verify = max_verify
        self.verify_logits = torch.zeros(max_verify, c.vocab_size, device=device, dtype=dtype)
        self.verify_graphs: dict[tuple[int, int], torch.cuda.CUDAGraph] = {}
        # The linear layers' states before a verified window (`snapshot`, `rollback`).
        self.saved_conv = {i: torch.zeros_like(t) for i, t in self.conv.items()}
        self.saved_recurrent = {i: torch.zeros_like(t) for i, t in self.recurrent.items()}
        # Prefixes: (length, the linear layers' states after it, its keys/values); `active` holds its keys/values now.
        self.prefixes: dict[str, tuple[int, dict, dict, dict, dict]] = {}
        self.active: str | None = None

    # MARK: The forward pass on the fixed buffers

    @torch.inference_mode()
    def _forward(self, ids: torch.Tensor, start: torch.Tensor, every: bool = False, slots: int | None = None) -> torch.Tensor:
        """`slots`: the key/value slots attention reads (all when None); start + T must fit."""
        T = ids.shape[0]
        slots = slots or self.max_tokens
        positions = start + self.slots[:T]
        x = self.embed(ids)[None]
        cos, sin = self.rotary(x, positions.view(1, 1, T).expand(3, 1, T))
        # Full attention sees every slot up to its own position (the prefix and this input), as a
        # mask per row of the folded query (see `_attention`).
        allowed = self.slots[None, :slots] <= positions[:, None]
        allowed = allowed.repeat(self.config.num_attention_heads // self.config.num_key_value_heads, 1)[None, None]
        for i, layer in enumerate(self.layers):
            residual = x
            h = layer.input_layernorm(x)
            if self.kinds[i] == "linear_attention":
                h = self._linear(layer.linear_attn, h, i)
            else:
                h = self._attention(layer.self_attn, h, i, positions, cos, sin, allowed)
            x = residual + h
            residual = x
            x = residual + layer.mlp(layer.post_attention_layernorm(x))
        if every:
            return self.lm_head(self.norm(x))[0]
        x = self.norm(x[:, -1:])
        return self.lm_head(x)[:, -1]

    def _linear(self, attn, h, i):
        T = h.shape[1]
        mixed = attn.in_proj_qkv(h)
        z = attn.in_proj_z(h).reshape(1, T, -1, attn.head_v_dim)
        b, a = attn.in_proj_b(h), attn.in_proj_a(h)
        weight = attn.conv1d.weight.squeeze(1)
        if T == 1:
            # One step: shift the stored inputs, convolve and update in one kernel (transformers' decode).
            mixed, _ = causal_conv1d_update(mixed, self.conv[i], weight=weight, activation="silu")
        else:
            # Causal conv over the stored last inputs and these (as transformers' cached path).
            history = torch.cat([self.conv[i], mixed.transpose(1, 2)], dim=-1)
            self.conv[i].copy_(history[:, :, -self.conv[i].shape[-1]:])
            mixed = F.silu(F.conv1d(history[:, :, 1:], attn.conv1d.weight, None, groups=history.shape[1]))
            mixed = mixed.transpose(1, 2)
        q, k, v = torch.split(mixed, [attn.key_dim, attn.key_dim, attn.value_dim], dim=-1)
        q = q.reshape(1, T, -1, attn.head_k_dim)
        k = k.reshape(1, T, -1, attn.head_k_dim)
        v = v.reshape(1, T, -1, attn.head_v_dim)
        beta = b.sigmoid()
        g = -attn.A_log.float().exp() * F.softplus(a.float() + attn.dt_bias)
        if T == 1:
            # The single-step kernel shares each key head with its value heads itself (no repeat).
            out, state = fused_recurrent_gated_delta_rule(q, k, v, g=g, beta=beta, initial_state=self.recurrent[i],
                                                          output_final_state=True, use_qk_l2norm_in_kernel=True)
        else:
            repeat = attn.num_v_heads // attn.num_k_heads
            if repeat > 1:
                q = q.repeat_interleave(repeat, dim=2)
                k = k.repeat_interleave(repeat, dim=2)
            out, state = chunk_gated_delta_rule(q, k, v, g=g, beta=beta, initial_state=self.recurrent[i],
                                                output_final_state=True, use_qk_l2norm_in_kernel=True)
        self.recurrent[i].copy_(state)
        out = attn.norm(out.reshape(-1, attn.head_v_dim), z.reshape(-1, attn.head_v_dim))
        return attn.out_proj(out.reshape(1, T, -1))

    def _attention(self, attn, h, i, positions, cos, sin, allowed):
        T = h.shape[1]
        q, gate = torch.chunk(attn.q_proj(h).view(1, T, -1, attn.head_dim * 2), 2, dim=-1)
        gate = gate.reshape(1, T, -1)
        q = attn.q_norm(q).transpose(1, 2)
        k = attn.k_norm(attn.k_proj(h).view(1, T, -1, attn.head_dim)).transpose(1, 2)
        v = attn.v_proj(h).view(1, T, -1, attn.head_dim).transpose(1, 2)
        q, k = _rotary(q, k, cos, sin)
        self.keys[i].index_copy_(2, positions, k)
        self.values[i].index_copy_(2, positions, v)
        # Grouped-query attention as plain attention: the query heads of one key/value head become
        # rows of one longer query ([1, kv heads, group × T, dim]), `allowed` repeats per group.
        kv_heads, slots = self.keys[i].shape[1], allowed.shape[-1]
        q = q.reshape(1, kv_heads, -1, attn.head_dim)
        out = F.scaled_dot_product_attention(q, self.keys[i][:, :, :slots], self.values[i][:, :, :slots], attn_mask=allowed, scale=attn.scaling)
        out = out.reshape(1, -1, T, attn.head_dim)
        out = out.transpose(1, 2).reshape(1, T, -1) * torch.sigmoid(gate)
        return attn.o_proj(out)

    # MARK: Graphs

    def buckets(self, T: int) -> tuple[int, ...]:
        """The key/value slot counts input length T gets graphs for."""
        return self.kv_slots if T <= self.max_verify else (self.max_tokens,)

    def bucket(self, T: int, start: int) -> int:
        """The fewest slots that hold positions start…start+T-1 among T's graphs."""
        return next(n for n in self.buckets(T) if start + T <= n)

    def capture(self, lengths, every: bool = False, slots: int | None = None) -> None:
        """Captures the graphs per input length (every bucket, or `slots` only; state is saved
        around it, so capturing changes nothing); `every`: the verify graphs."""
        graphs = self.verify_graphs if every else self.graphs
        saved = self._save()
        stream = torch.cuda.Stream()
        stream.wait_stream(torch.cuda.current_stream())
        with torch.cuda.stream(stream):
            for T in lengths:
                for n in ((slots,) if slots else self.buckets(T)):
                    if (T, n) in graphs:
                        continue
                    out = self.verify_logits[:T] if every else self.logits
                    # Scratch positions at the bucket's end, so the prefix's keys and values stay intact.
                    self.start.fill_(n - T)
                    for _ in range(2):  # Triton autotuning and allocator warm-up happen outside the capture
                        self._restore(saved)
                        out.copy_(self._forward(self.ids[:T], self.start, every, n))
                    graph = torch.cuda.CUDAGraph()
                    with torch.cuda.graph(graph, pool=self.pool, stream=stream):
                        out.copy_(self._forward(self.ids[:T], self.start, every, n))
                    self.pool = graph.pool()
                    graphs[T, n] = graph
        torch.cuda.current_stream().wait_stream(stream)
        self._restore(saved)

    def run(self, ids: list[int], start: int) -> torch.Tensor:
        """`ids` at positions start…: the last token's logits (a graph when one fits)."""
        token_ids(ids, self.vocab_size)
        if type(start) is not int or start < 0:
            raise ValueError("start must be a nonnegative position")
        T = len(ids)
        if start + T > self.max_tokens:
            raise ValueError(f"the decision needs {start + T} positions, the buffers hold {self.max_tokens}")
        graph = None
        if T <= self.max_graph_tokens:
            n = self.bucket(T, start)
            if (T, n) not in self.graphs:
                self.capture([T], slots=n)
            graph = self.graphs[T, n]
        if graph is None:
            return self._forward(torch.tensor(ids, device=self.device), torch.tensor(start, device=self.device))
        self.ids[:T].copy_(torch.tensor(ids), non_blocking=True)
        self.start.fill_(start)
        graph.replay()
        return self.logits

    def verify(self, ids: list[int], start: int) -> torch.Tensor:
        """`ids` (2…max_verify) at positions start…: every position's logits."""
        token_ids(ids, self.vocab_size)
        if type(start) is not int or start < 0:
            raise ValueError("start must be a nonnegative position")
        T = len(ids)
        if start + T > self.max_tokens:
            raise ValueError(f"the rewrite needs {start + T} positions, the buffers hold {self.max_tokens}")
        n = self.bucket(T, start)
        if (T, n) not in self.verify_graphs:
            self.capture([T], every=True, slots=n)
        self.ids[:T].copy_(torch.tensor(ids), non_blocking=True)
        self.start.fill_(start)
        self.verify_graphs[T, n].replay()
        return self.verify_logits[:T]

    def snapshot(self) -> None:
        """Keeps the linear layers' states (the full-attention keys and values need no copy: a
        position past the accepted tokens is masked and written again later)."""
        for i, t in self.conv.items():
            self.saved_conv[i].copy_(t)
        for i, t in self.recurrent.items():
            self.saved_recurrent[i].copy_(t)

    def rollback(self) -> None:
        for i, t in self.saved_conv.items():
            self.conv[i].copy_(t)
        for i, t in self.saved_recurrent.items():
            self.recurrent[i].copy_(t)

    # MARK: State

    def _save(self):
        return ({i: t.clone() for i, t in self.conv.items()}, {i: t.clone() for i, t in self.recurrent.items()})

    def _restore(self, saved) -> None:
        conv, recurrent = saved
        for i, t in conv.items():
            self.conv[i].copy_(t)
        for i, t in recurrent.items():
            self.recurrent[i].copy_(t)

    @torch.inference_mode()
    def add_prefix(self, digest: str, ids: list[int]) -> None:
        token_ids(ids, self.vocab_size, limit=self.max_tokens)
        positions(len(ids), self.max_tokens)
        if digest in self.prefixes:
            return
        for t in self.conv.values():
            t.zero_()
        for t in self.recurrent.values():
            t.zero_()
        self._forward(torch.tensor(ids, device=self.device), torch.tensor(0, device=self.device))
        conv, recurrent = self._save()
        keys = {i: t[:, :, : len(ids)].clone() for i, t in self.keys.items()}
        values = {i: t[:, :, : len(ids)].clone() for i, t in self.values.items()}
        self.prefixes[digest] = (len(ids), conv, recurrent, keys, values)
        self.active = digest

    def begin(self, digest: str) -> int:
        """Restores the state right after prefix `digest`; returns its length (the next position)."""
        length, conv, recurrent, keys, values = self.prefixes[digest]
        self._restore((conv, recurrent))
        if self.active != digest:
            for i, t in keys.items():
                self.keys[i][:, :, :length].copy_(t)
                self.values[i][:, :, :length].copy_(values[i])
            self.active = digest
        return length

    def forget(self, digest: str) -> None:
        self.prefixes.pop(digest, None)
        if self.active == digest:
            self.active = None


def _rotary(q, k, cos, sin):
    """transformers' apply_rotary_pos_emb (partial rotary: the first cos.shape[-1] dims)."""
    cos, sin = cos.unsqueeze(1), sin.unsqueeze(1)
    d = cos.shape[-1]

    def rotate(x):
        x1, x2 = x[..., : d // 2], x[..., d // 2 : d]
        return torch.cat((-x2, x1), dim=-1)

    q = torch.cat([q[..., :d] * cos + rotate(q) * sin, q[..., d:]], dim=-1)
    k = torch.cat([k[..., :d] * cos + rotate(k) * sin, k[..., d:]], dim=-1)
    return q, k
