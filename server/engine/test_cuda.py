"""Opt-in CUDA regressions; requires the engine image and its cached Qwen config.

Run in an isolated GPU container with the model cache mounted read-only. This uses the
pinned Qwen 4B vocabulary, head dimensions and attention types, with random weights and
a reduced model width/layer count so it fits alongside the live service. It tests CUDA
execution and request isolation, not the full model's transcription/rewrite quality.
Missing CUDA or the cached config is a failure, never a silently skipped check.
"""
import copy
import unittest
from collections import OrderedDict
from unittest.mock import patch

import torch
from transformers import AutoConfig, Qwen3_5ForCausalLM

from operator_server import models
from operator_server.qwen_graph import GraphedQwen


class CudaSecurity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not torch.cuda.is_available():
            raise RuntimeError("test_cuda.py requires an NVIDIA GPU")
        torch.set_num_threads(2)
        # Bound this test process's allocator while the production service stays online.
        torch.cuda.set_per_process_memory_fraction(0.12)
        torch.manual_seed(14)
        config = copy.deepcopy(AutoConfig.from_pretrained(
            models.QWEN.repo, revision=models.QWEN.revision, local_files_only=True).text_config)
        config.hidden_size = 256
        config.intermediate_size = 512
        config.num_hidden_layers = 4
        config.layer_types = config.layer_types[:4]
        cls.model = Qwen3_5ForCausalLM(config).to(device="cuda", dtype=torch.bfloat16).eval()
        cls.graph = GraphedQwen(cls.model)
        print(f"CUDA: {torch.cuda.get_device_name(0)}; torch {torch.__version__}; "
              f"vocabulary {config.vocab_size}; layers {config.layer_types}", flush=True)

    def setUp(self):
        self.graph.prefixes.clear()
        self.graph.active = None
        # Use the real Decider methods without loading a second full 4B model.
        self.decider = models.Decider.__new__(models.Decider)
        self.decider.model = self.model
        self.decider.device = "cuda"
        self.decider.graph = self.graph
        self.decider.vocab_size = self.graph.vocab_size
        self.decider.prefixes = OrderedDict()
        self.decider.prefix_lengths = {}
        self.prefix = self.decider.add_prefix([1, 2, 3])

    def state(self):
        return {f"{group}:{key}": tensor.clone()
                for group in ("keys", "values", "conv", "recurrent")
                for key, tensor in getattr(self.graph, group).items()}

    def reject_without_mutation(self, action):
        before = self.state()
        prefixes = list(self.graph.prefixes)
        recency = list(self.decider.prefixes)
        lengths = dict(self.decider.prefix_lengths)
        active = self.graph.active
        with self.assertRaises(ValueError):
            action()
        torch.cuda.synchronize()
        for name, tensor in self.state().items():
            self.assertTrue(torch.equal(tensor, before[name]), name)
        self.assertEqual(list(self.graph.prefixes), prefixes)
        self.assertEqual(list(self.decider.prefixes), recency)
        self.assertEqual(self.decider.prefix_lengths, lengths)
        self.assertEqual(self.graph.active, active)
        # Run valid inference after every rejected request: a poisoned context fails here.
        logits = self.graph.run([7], self.graph.begin(self.prefix))
        self.assertTrue(torch.isfinite(logits).all().item())
        torch.cuda.synchronize()

    def test_invalid_prefix_preserves_cuda_state(self):
        for ids in ([1] * 2049, [-1], [self.graph.vocab_size], [True], [1.5], []):
            with self.subTest(ids=ids[:3]):
                self.reject_without_mutation(lambda: self.decider.add_prefix(ids))
                self.reject_without_mutation(lambda: self.graph.add_prefix("invalid", ids))

    def test_entire_decision_is_validated_before_begin(self):
        valid = {"forced": [], "allowed": [0, 1]}
        for ids, items, threshold in (
            ([-1], [valid], .3),
            ([7], [valid, {"forced": [self.graph.vocab_size], "allowed": [0]}], .3),
            ([7], [valid, {"forced": [], "allowed": [-1]}], .3),
            ([7], [{"forced": [], "allowed": []}], .3),
            ([7] * 2048, [valid], .3),
            ([7], [valid], float("nan")),
        ):
            with self.subTest(input=ids[:3], threshold=threshold):
                self.reject_without_mutation(
                    lambda: self.decider.decide(self.prefix, ids, items, threshold))
        choices, probabilities = self.decider.decide(self.prefix, [7], [valid, valid], .3)
        self.assertEqual(len(choices), 2)
        self.assertTrue(all(0 <= choice < 2 for choice in choices))
        self.assertTrue(all(abs(sum(p) - 1) < 1e-5 for p in probabilities))

    def test_rewrite_arrays_and_total_capacity_are_validated(self):
        for ids, stop, drafts in (
            ([self.graph.vocab_size], [], None),
            ([7], [-1], None),
            ([7], [], [[self.graph.vocab_size]]),
            ([7], [], [[True]]),
            ([7] * 2040, [], None),
        ):
            with self.subTest(input=ids[:3], stop=stop):
                self.reject_without_mutation(
                    lambda: self.decider.rewrite(self.prefix, ids, 8, stop, drafts))
        baseline = self.decider.rewrite(self.prefix, [7], 4, [])
        speculative = self.decider.rewrite(self.prefix, [7], 4, [], [baseline])
        self.assertEqual(len(baseline), 4)
        self.assertEqual(len(speculative), 4)
        self.assertTrue(self.graph.verify_graphs, "speculative rewrite must replay a verify graph")
        self.assertTrue(all(0 <= token < self.graph.vocab_size for token in speculative))

    def test_graph_replay_verify_and_rollback(self):
        for length in (1, 2, 9, self.graph.max_graph_tokens):
            position = self.graph.begin(self.prefix)
            logits = self.graph.run([7] * length, position).clone()
            self.assertIn((length, self.graph.bucket(length, position)), self.graph.graphs)
            self.assertTrue(torch.isfinite(logits).all().item())
            replay = self.graph.run([7] * length, self.graph.begin(self.prefix)).clone()
            self.assertTrue(torch.equal(logits, replay), "same prefix must give the same replay")
        position = self.graph.begin(self.prefix)
        before = self.state()
        self.graph.snapshot()
        logits = self.graph.verify([7] * self.graph.max_verify, position)
        self.assertEqual(tuple(logits.shape), (self.graph.max_verify, self.graph.vocab_size))
        self.assertTrue(torch.isfinite(logits).all().item())
        self.graph.rollback()
        after = self.state()
        for name in before:
            if name.startswith(("conv:", "recurrent:")):
                self.assertTrue(torch.equal(before[name], after[name]), name)
        for action in (
            lambda: self.graph.run([-1], position),
            lambda: self.graph.run([7], -1),
            lambda: self.graph.run([7], self.graph.max_tokens),
            lambda: self.graph.verify([7, self.graph.vocab_size], position),
            lambda: self.graph.verify([7, 7], self.graph.max_tokens - 1),
        ):
            self.reject_without_mutation(action)

    def test_exact_cache_boundary_and_prefix_switching(self):
        full = self.decider.add_prefix([2] * self.graph.max_tokens)
        self.assertEqual(self.graph.begin(full), self.graph.max_tokens)
        short = self.decider.rewrite(self.prefix, [7], 2, [])
        other = self.decider.add_prefix([4] * (self.graph.max_tokens - 4))
        self.assertEqual(len(self.decider.rewrite(other, [7], 3, [])), 3)
        self.assertEqual(self.decider.rewrite(self.prefix, [7], 2, []), short)
        torch.cuda.synchronize()


    def test_actual_use_retains_hot_prefix_and_exact_tokens(self):
        for graphs in (False, True):
            for kind in ('rewrite', 'decide'):
                with self.subTest(graphs=graphs, kind=kind), patch.object(models, 'GRAPHS', graphs):
                    self.decider.prefixes.clear(); self.decider.prefix_lengths.clear()
                    self.graph.prefixes.clear(); self.graph.active = None
                    keys = [self.decider.add_prefix([i + 1] * 32) for i in range(16)]
                    def use(digest):
                        if kind == 'rewrite':
                            return self.decider.rewrite(digest, [7], 4, [])
                        return self.decider.decide(digest, [7], [{'forced': [], 'allowed': [0, 1]}], .3)
                    before = use(keys[0])
                    self.assertEqual(use(keys[0]), before)
                    self.decider.add_prefix([17] * 32)
                    self.assertIn(keys[0], self.decider.prefixes)
                    self.assertNotIn(keys[1], self.decider.prefixes)
                    self.assertEqual(len(self.decider.prefixes), 16)
                    self.assertEqual(use(keys[0]), before)
                    with self.assertRaises(KeyError): use(keys[1])
                    self.decider.add_prefix([2] * 32)
                    self.assertEqual(use(keys[0]), before)
                    if graphs:
                        self.assertEqual(set(self.graph.prefixes), set(self.decider.prefixes))
                    torch.cuda.synchronize()

if __name__ == "__main__":
    unittest.main(verbosity=2)
