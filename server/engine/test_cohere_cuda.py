"""Opt-in Cohere checks on a GPU: drafted decoding against plain step decoding at every boundary.

Run in the engine image with the pinned Cohere cache and about 7 GB of free GPU memory:

    HF_HUB_OFFLINE=1 python test_cohere_cuda.py

The audio is the spoken-digit fixture repeated (no private recording). Never connect to the
running server. Missing CUDA is a failure, never a silently skipped check.
"""
import gc
import os
import unittest
from pathlib import Path

import numpy as np
import soundfile
import torch
from scipy.signal import resample_poly
from transformers import AutoModelForSpeechSeq2Seq, AutoProcessor

from operator_server import cohere_features, models
from operator_server.cohere_graph import ENCODER_FRAMES, EOS, TOKEN_SLOTS, VERIFY_TOKENS, GraphedCohere

RATE = models.RATE
HERE = Path(__file__).resolve().parent
LOADED = {}


def load():
    """The pinned model and processor, once for every class here."""
    if not LOADED:
        if not torch.cuda.is_available():
            raise RuntimeError("test_cohere_cuda.py requires an NVIDIA GPU")
        torch.set_num_threads(2)
        # Bound this test process's allocator while the production service stays online.
        torch.cuda.set_per_process_memory_fraction(float(os.environ.get("OPERATOR_TEST_GPU_FRACTION", "0.3")))
        m = models.Models.__new__(models.Models)
        m.device = "cuda"
        m.cohere_processor = AutoProcessor.from_pretrained(models.COHERE.repo, revision=models.COHERE.revision)
        m.cohere = models.on_device(AutoModelForSpeechSeq2Seq.from_pretrained(
            models.COHERE.repo, revision=models.COHERE.revision, dtype=torch.bfloat16), "cohere", "cuda")
        LOADED["models"] = m
        word, rate = soundfile.read(HERE / "fixtures" / "three-jackson.wav", dtype="float32")
        LOADED["word"] = resample_poly(word, RATE, rate).astype(np.float32)
    return LOADED["models"]


def digits(seconds: float, seed: int = 1) -> np.ndarray:
    """The fixture's digit said again and again, at changing loudness, with short gaps."""
    rng = np.random.default_rng(seed)
    parts, total = [], 0
    while total < seconds * RATE:
        parts += [LOADED["word"] * rng.uniform(0.4, 1.0), np.zeros(int(rng.uniform(0.08, 0.5) * RATE), dtype=np.float32)]
        total += parts[-2].size + parts[-1].size
    return np.concatenate(parts)[: int(seconds * RATE)]


class NoEnd(torch.nn.Module):
    """An output layer that never chooses the end token, so decoding runs to its limit."""

    def __init__(self, layer):
        super().__init__()
        self.layer = layer
        self.weight = layer.weight
        self.end = torch.tensor([EOS], device=layer.weight.device)

    def forward(self, x):
        return self.layer(x).index_fill(-1, self.end, float("-inf"))


class Wrong(GraphedCohere):
    """A graph whose verify passes can be made to answer wrongly: {position: (token, gap)}."""

    spoil: dict = {}

    def _replay(self, key):
        super()._replay(key)
        if key[0] == "verify":
            for position, (token, gap) in self.spoil.items():
                if token is not None:
                    self.choices[position].fill_(token)
                if gap is not None:
                    self.gaps[position].fill_(gap)


class Base(unittest.TestCase):
    graph_class = Wrong
    no_end = False

    @classmethod
    def setUpClass(cls):
        cls.m = load()
        cls.graph = cls.graph_class(cls.m.cohere)
        if cls.no_end:
            cls.graph.proj_out = NoEnd(cls.graph.proj_out)
        cls.m.cohere_graph = cls.graph
        cls.prompt = cls.m.cohere_prompt("en", "clean")
        cls.graph.warm_up((len(cls.prompt), len(cls.prompt) - 1))
        cls.captured = len(cls.graph.graphs)

    @classmethod
    def tearDownClass(cls):
        cls.m.cohere_graph = None
        del cls.graph
        gc.collect()
        torch.cuda.empty_cache()

    def setUp(self):
        self.graph.spoil = {}
        self.graph.tie_gap = 0.5

    def tearDown(self):
        self.assertEqual(self.graph.eager_runs, 0, "a pass ran without a captured graph")
        self.assertEqual(len(self.graph.graphs), self.captured, "a graph was captured during a call")

    def features(self, audio):
        return self.m._features(audio, "clean")

    def serial(self, audio, limit=None, prompt=None):
        """Plain step decoding: (tokens, the gap of each token's two best logits)."""
        features, mask = self.features(audio)
        limit = limit or int(12 * min(len(audio) / RATE, 35) + 24)
        prompt = prompt or self.prompt
        tokens = self.graph.generate(features, mask, prompt, limit)
        steps = len(tokens) + (1 if len(tokens) < min(limit, self.graph.max_tokens - len(prompt) - 1) else 0)
        return tokens, self.graph.gaps[len(prompt):len(prompt) + steps].tolist()

    def drafted(self, audio, draft, limit=None, prompt=None):
        features, mask = self.features(audio)
        limit = limit or int(12 * min(len(audio) / RATE, 35) + 24)
        return self.graph.generate(features, mask, prompt or self.prompt, limit, draft)


class Speculation(Base):
    def other(self, token):
        """A token that is not `token`, the end token or a prompt token."""
        return 500 + (token + 1) % 1000

    def test_every_draft_gives_the_step_graphs_tokens(self):
        short = digits(3, 1)
        few, _ = self.serial(short)
        for draft in (few, few + [self.other(0)] * 3, [self.other(0)], [EOS], few[:1]):
            self.assertEqual(self.drafted(short, draft), few)
        # The model answers some of the repeated-digit clips with one token: use three it writes out.
        clips = []
        for seconds, seed in ((12, 2), (8, 5), (14, 8), (16, 3), (10, 6), (12, 9), (19, 14), (26, 3), (9, 13)):
            audio = digits(seconds, seed)
            tokens, gaps = self.serial(audio)
            if len(tokens) > 8:
                clips.append((seconds, audio, tokens, gaps))
        self.assertGreaterEqual(len(clips), 3, "the fixture audio gave no text")
        for seconds, audio, tokens, gaps in clips[:3]:
            n = len(tokens)
            drafts = {
                "the same tokens": tokens,
                "a start": tokens[: n // 3],
                "all but the last": tokens[:-1],
                "one token": tokens[:1],
                "longer": tokens + [self.other(tokens[-1])] * 7,
                "wrong at the first": [self.other(tokens[0])] + tokens[1:],
                "wrong in the middle": tokens[: n // 2] + [self.other(tokens[n // 2])] + tokens[n // 2 + 1:],
                "wrong at the last": tokens[:-1] + [self.other(tokens[-1])],
                "wrong everywhere": [self.other(t) for t in tokens],
                "a token dropped": tokens[: n // 2] + tokens[n // 2 + 1:],
                "a token added": tokens[: n // 2] + [self.other(tokens[n // 2])] + tokens[n // 2:],
                "an end token inside": tokens[: n // 2] + [EOS] + tokens[n // 2:],
                "only an end token": [EOS],
                "the tail first": tokens[n // 2:] + tokens[: n // 2],
            }
            for name, draft in drafts.items():
                self.assertEqual(self.drafted(audio, draft), tokens, f"{seconds} s, draft: {name}")
            # A draft that holds costs a pass or two, not one per token (the tie guard adds steps
            # only where two logits are within its gap).
            self.drafted(audio, tokens)
            close = sum(gap < self.graph.tie_gap for gap in gaps)
            if not close:
                self.assertLessEqual(self.graph.passes, 2)
                self.assertEqual(self.graph.ties, 0)
            else:
                self.assertLessEqual(self.graph.passes, 2 + n + close)
            # No draft and an empty one are plain step decoding.
            self.assertEqual(self.drafted(audio, []), tokens)
            self.assertEqual(self.drafted(audio, None), tokens)

    def test_limits(self):
        audio = digits(12, 2)
        tokens, _ = self.serial(audio)
        for limit in (1, 2, len(tokens) - 1, len(tokens), len(tokens) + 1):
            cut, _ = self.serial(audio, limit)
            self.assertEqual(cut, tokens[:limit])
            for draft in (tokens, tokens[:limit], tokens[: limit // 2], [self.other(t) for t in tokens]):
                self.assertEqual(self.drafted(audio, draft, limit), cut, f"limit {limit}")

    def test_the_automatic_prompt(self):
        audio = digits(8, 5)
        prompt = self.prompt[:-1]
        tokens, _ = self.serial(audio, prompt=prompt)
        self.assertIn(tokens[0], self.m.language_ids)
        for draft in (tokens, tokens[1:], tokens[:1], [self.other(tokens[0])] + tokens[1:]):
            self.assertEqual(self.drafted(audio, draft, prompt=prompt), tokens)

    def test_the_tie_guard_gives_close_calls_to_the_step_graphs(self):
        audio = digits(12, 2)
        tokens, gaps = self.serial(audio)
        P, n = len(self.prompt), len(tokens)
        # Every position guarded: the whole transcript comes from the step graphs.
        self.graph.tie_gap = float("inf")
        self.assertEqual(self.drafted(audio, tokens), tokens)
        self.assertGreaterEqual(self.graph.ties, 1)
        self.assertGreaterEqual(self.graph.replayed, n - 1)
        # No guard: no step graph beyond the verify pass.
        self.graph.tie_gap = 0.0
        self.drafted(audio, tokens)
        self.assertEqual((self.graph.ties, self.graph.replayed), (0, 0))
        self.graph.tie_gap = 0.5
        middle = P + n // 2
        wrong = self.other(tokens[n // 2])
        # A verify pass that calls a close position wrongly: the guard asks the step graphs.
        self.graph.spoil = {middle: (wrong, 0.0)}
        self.assertEqual(self.drafted(audio, tokens), tokens)
        self.assertGreaterEqual(self.graph.ties, 1)
        # A close position called rightly: the same tokens, and the draft goes on after it.
        self.graph.spoil = {middle: (None, 0.25)}
        self.assertEqual(self.drafted(audio, tokens), tokens)
        self.assertGreaterEqual(self.graph.ties, 1)
        # Without the guard the wrong call is taken: the guard is what put it right.
        self.graph.tie_gap = 0.0
        self.graph.spoil = {middle: (wrong, 0.0)}
        self.assertNotEqual(self.drafted(audio, tokens), tokens)
        self.graph.tie_gap = 0.5
        # A wrong call with a wide gap is what the guard cannot see. A close position after it
        # sends the step graphs over the stretch, and they put it right.
        before = self.graph.corrected
        self.graph.spoil = {middle: (wrong, 9.0), middle + 2: (None, 0.0)}
        self.assertEqual(self.drafted(audio, tokens[: n // 2] + [wrong] + tokens[n // 2 + 1:]), tokens)
        self.assertGreaterEqual(self.graph.corrected, before + 1)
        # A close call at the first new token, at the last, and at the end token.
        for position in (P, P + n - 1, P + n):
            self.graph.spoil = {position: (wrong, 0.0)}
            self.assertEqual(self.drafted(audio, tokens), tokens, position)

    def test_a_step_after_a_verify_pass_is_guarded_too(self):
        audio = digits(12, 2)
        tokens, gaps = self.serial(audio)
        n = len(tokens)
        # The draft ends early: the rest is single steps on the verify pass's keys and values.
        self.graph.tie_gap = float("inf")
        self.assertEqual(self.drafted(audio, tokens[: n // 2]), tokens)
        self.assertGreaterEqual(self.graph.replayed, n // 2)
        self.graph.tie_gap = 0.5
        self.assertEqual(self.drafted(audio, tokens[: n // 2]), tokens)

    def test_no_state_leaks_between_calls(self):
        long, short, other = digits(30, 6), digits(3, 7), digits(14, 8)
        want = {name: self.serial(audio)[0] for name, audio in (("long", long), ("short", short), ("other", other))}
        audio = {"long": long, "short": short, "other": other}
        order = ["long", "short", "other", "short", "long", "other", "long", "short"]
        reserved = torch.cuda.memory_reserved()
        for round_ in range(3):
            previous = None
            for name in order:
                # The call before, of other audio, as the draft: every token of it is rejected or checked.
                draft = want[previous] if previous and round_ else (want[name] if round_ == 0 else None)
                self.assertEqual(self.drafted(audio[name], draft), want[name], f"{name} after {previous}")
                self.assertEqual(self.serial(audio[name])[0], want[name])
                previous = name
        self.assertEqual(torch.cuda.memory_reserved(), reserved)

    def test_each_chunk_in_its_own_bucket(self):
        # A chunk decodes to the same tokens in its own bucket and in any larger one, where no
        # two logits are close (a bucket changes the encoder's rounding).
        for seconds, seed in ((2, 11), (4.9, 12), (9, 13), (19, 14)):
            audio = digits(seconds, seed)
            features, mask = self.features(audio)
            frames = features.shape[1]
            own = GraphedCohere.bucket(frames)
            tokens, gaps = self.serial(audio)
            if min(gaps) < 1.0:
                continue
            for bucket in [b for b in ENCODER_FRAMES if b > own]:
                self.graph.features[bucket].zero_()
                self.graph.features[bucket][:, :frames].copy_(features)
                self.graph.masks[bucket].zero_()
                self.graph.masks[bucket][:, :frames].copy_(mask)
                self.graph._replay(("encode", bucket))
                self.graph.passes = self.graph.ties = self.graph.replayed = self.graph.serial = 0
                self.assertEqual(self.graph._steps(bucket // 8, self.prompt, int(12 * seconds + 24)), tokens, f"{seconds} s in {bucket}")

    def test_the_top_bucket(self):
        audio = digits(35, 4)
        features, mask = self.features(audio)
        self.assertEqual(features.shape[1], 3501)
        self.assertEqual(self.graph.encode(features, mask), 3520 // 8)
        self.assertEqual(int(self.graph.frames), -(-3500 // 8))
        with self.assertRaisesRegex(ValueError, "at most 3520"):
            self.graph.encode(torch.zeros(1, 3521, 128, device="cuda", dtype=torch.bfloat16), None)
        # models.py sends such a chunk to transformers' own code.
        wide = torch.cat([features, features[:, :20]], dim=1)
        wide_mask = torch.cat([mask, mask[:, :20]], dim=1)
        real = models.Models._features
        try:
            models.Models._features = lambda self_, samples, mode: (wide, wide_mask)
            text, language = self.m.transcribe_auto(audio[: 5 * RATE], "en")
        finally:
            models.Models._features = real
        self.assertEqual(language, "en")
        self.assertIsInstance(text, str)

    def test_a_session_over_a_growing_recording(self):
        audio = digits(84, 9)
        session = models.TranscribeSession()
        reused = 0
        for end in [int(t * RATE) for t in (3, 9, 21, 33, 36, 41, 58, 71.5, 77, 84)]:
            want = self.m.transcribe_auto(audio[:end], "en")
            self.assertEqual(self.m.transcribe_auto(audio[:end], "en", session=session), want, end / RATE)
            reused += session.reused
        self.assertGreaterEqual(reused, 5)
        self.assertEqual(self.m.transcribe_auto(audio, None, session=session), self.m.transcribe_auto(audio, None))

    def test_gpu_features_are_the_processors_within_rounding(self):
        self.assertEqual(models.MEL, "cpu", "the GPU features change close calls: they are opt-in")
        gpu = cohere_features.GpuFeatures(self.m.cohere_processor.feature_extractor, "cuda")
        for seconds in (0.7, 6, 35):
            audio = digits(seconds, int(seconds))
            cpu = self.m.cohere_processor.apply_transcription_request(audio, language="en", transcript_mode="clean")
            features, mask = gpu(audio)
            self.assertEqual(features.shape, cpu["input_features"].shape)
            self.assertEqual(mask.cpu().tolist(), cpu["attention_mask"].long().tolist())
            self.assertLess(float((features.cpu() - cpu["input_features"]).abs().max()), 2e-3)


class NearCapacity(Base):
    """Decoding that never ends: the transcript runs to the buffers' last positions."""

    no_end = True

    def test_drafts_up_to_the_last_position(self):
        audio = digits(20, 21)
        P = len(self.prompt)
        limit = TOKEN_SLOTS[-1] - P - 1
        tokens, _ = self.serial(audio, limit=10_000)
        self.assertEqual(len(tokens), limit)  # 505 new tokens: positions up to 510 are decided
        self.assertNotIn(EOS, tokens)
        self.assertEqual(VERIFY_TOKENS[-1], TOKEN_SLOTS[-1])
        for name, draft in {
            "the same tokens": tokens,
            "ten short": tokens[:-10],
            "two short": tokens[:-2],
            "wrong near the end": tokens[:-6] + [7] + tokens[-5:],
            "wrong at 255, 256 and 257": tokens[:255 - P] + [7, 8, 9] + tokens[258 - P:],
            "longer than the buffers": tokens + tokens[:100],
            "wrong everywhere": [7] * len(tokens),
        }.items():
            self.assertEqual(self.drafted(audio, draft, limit=10_000), tokens, name)
        for cut in (limit, limit - 1, 300, 257 - P, 256 - P, 255 - P, 64 - P, 63 - P):
            want, _ = self.serial(audio, limit=cut)
            self.assertEqual(want, tokens[:cut])
            self.assertEqual(self.drafted(audio, tokens, limit=cut), want, cut)
            self.assertEqual(self.drafted(audio, tokens[: cut // 2], limit=cut), want, cut)
        self.graph.tie_gap = float("inf")
        self.assertEqual(self.drafted(audio, tokens, limit=10_000), tokens)


if __name__ == "__main__":
    unittest.main(verbosity=2)
