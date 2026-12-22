"""Exact-prefix recency through real Decider methods, with small CPU model doubles.

Run with the engine image dependencies: python test_prefix_cache.py. No weights or data.
Both eager and graph branches execute; test_cuda.py covers real CUDA state separately.
"""
import asyncio
import threading
import unittest
from collections import OrderedDict
from types import SimpleNamespace
from unittest.mock import patch

import torch
from operator_server import models
from operator_server.server import OperatorServer


class FakeGraph:
    def __init__(self):
        self.prefixes = {}; self.active = None; self.prefills = 0; self.fail = False
    def add_prefix(self, digest, ids):
        self.prefixes[digest] = list(ids); self.prefills += 1
    def forget(self, digest):
        del self.prefixes[digest]
    def begin(self, digest):
        if self.fail:
            raise RuntimeError('injected inference failure')
        self.active = digest
        return len(self.prefixes[digest])
    def run(self, ids, position):
        return torch.arange(100, dtype=torch.float32).reshape(1, 100)


class FakeModel:
    def __init__(self):
        self.prefills = 0; self.fail = False
    def __call__(self, ids, past_key_values=None, use_cache=True):
        if self.fail:
            raise RuntimeError('injected inference failure')
        if past_key_values is None:
            self.prefills += 1
        return SimpleNamespace(past_key_values=list(ids[0].tolist()),
                               logits=torch.arange(100, dtype=torch.float32).reshape(1, 1, 100))


def decider():
    d = models.Decider.__new__(models.Decider)
    d.device = 'cpu'; d.vocab_size = 100; d.model = FakeModel(); d.graph = FakeGraph()
    d.prefixes = OrderedDict(); d.prefix_lengths = {}
    return d


def use(d, digest, kind):
    if kind == 'rewrite':
        return d.rewrite(digest, [7], 2, [])
    return d.decide(digest, [7], [{'forced': [], 'allowed': [0, 1]}], .3)


class PrefixRecency(unittest.TestCase):
    def test_hot_prefix_survives_churn_and_true_eviction_recovers(self):
        for graphs in (False, True):
            for kind in ('rewrite', 'decide'):
                with self.subTest(graphs=graphs, kind=kind), patch.object(models, 'GRAPHS', graphs):
                    d = decider(); keys = [d.add_prefix([i, 1]) for i in range(16)]
                    expected = use(d, keys[0], kind)
                    for _ in range(3):
                        self.assertEqual(use(d, keys[0], kind), expected)
                    new = d.add_prefix([16, 1])
                    self.assertIn(keys[0], d.prefixes)
                    self.assertNotIn(keys[1], d.prefixes)
                    self.assertEqual(len(d.prefixes), 16)
                    self.assertEqual(set(d.prefixes), set(d.prefix_lengths))
                    if graphs:
                        self.assertEqual(set(d.prefixes), set(d.graph.prefixes))
                    self.assertEqual(use(d, keys[0], kind), expected)
                    before = list(d.prefixes)
                    with self.assertRaises(KeyError):
                        use(d, keys[1], kind)
                    self.assertEqual(list(d.prefixes), before)
                    self.assertEqual(d.add_prefix([1, 1]), keys[1])
                    self.assertEqual(use(d, keys[1], kind), expected)
                    self.assertIn(new, d.prefixes)

    def test_invalid_requests_do_not_touch_any_cache(self):
        for graphs in (False, True):
            with self.subTest(graphs=graphs), patch.object(models, 'GRAPHS', graphs):
                d = decider(); key = d.add_prefix([1]); d.add_prefix([2])
                before = (list(d.prefixes.items()), dict(d.prefix_lengths), dict(d.graph.prefixes), d.graph.active)
                actions = [lambda: d.add_prefix([-1]), lambda: d.rewrite(key, [100], 2, []),
                           lambda: d.rewrite(key, [1], 2, [-1]), lambda: d.rewrite(key, [1], 2, [], [[100]]),
                           lambda: d.rewrite(key, [1], 0, []),
                           lambda: d.decide(key, [1], [{'forced': [], 'allowed': [0]}, {'forced': [100], 'allowed': [0]}], .3),
                           lambda: d.decide(key, [1], [{'forced': [], 'allowed': [0]}], float('nan'))]
                for action in actions:
                    with self.assertRaises(ValueError): action()
                    self.assertEqual((list(d.prefixes.items()), dict(d.prefix_lengths), dict(d.graph.prefixes), d.graph.active), before)

    def test_full_key_and_model_isolation(self):
        for graphs in (False, True):
            with patch.object(models, 'GRAPHS', graphs):
                a, b = decider(), decider()
                keys = [a.add_prefix(ids) for ids in ([1, 2], [2, 1], [1, 3], [1, 2, 4])]
                self.assertEqual(len(set(keys)), 4)
                b.add_prefix([1, 2]); other = b.add_prefix([9])
                before = list(b.prefixes)
                use(a, keys[0], 'rewrite')
                self.assertEqual(list(b.prefixes), before)
                self.assertEqual(list(b.prefixes)[-1], other)
                count = a.graph.prefills if graphs else a.model.prefills
                a.add_prefix([1, 2])
                self.assertEqual(a.graph.prefills if graphs else a.model.prefills, count)

    def test_valid_failed_inference_is_a_use(self):
        for graphs in (False, True):
            for kind in ('rewrite', 'decide'):
                with patch.object(models, 'GRAPHS', graphs):
                    d = decider(); key = d.add_prefix([1]); d.add_prefix([2])
                    d.graph.fail = d.model.fail = True
                    with self.assertRaisesRegex(RuntimeError, 'injected'):
                        use(d, key, kind)
                    self.assertEqual(list(d.prefixes)[-1], key)

    def test_gpu_queue_serializes_use_before_eviction(self):
        async def run():
            with patch.object(models, 'GRAPHS', True):
                d = decider(); keys = [d.add_prefix([i, 1]) for i in range(16)]
                server = OperatorServer(SimpleNamespace(sync=lambda: None), None, 'fixture', 'fixture')
                entered = threading.Event(); release = threading.Event(); order = []
                def held_use():
                    entered.set()
                    if not release.wait(3): raise AssertionError('test release timeout')
                    order.append('use'); return use(d, keys[0], 'rewrite')
                def register():
                    order.append('register'); return d.add_prefix([16, 1])
                try:
                    hot = asyncio.create_task(server.run(held_use))
                    self.assertTrue(await asyncio.to_thread(entered.wait, 3))
                    cold = asyncio.create_task(server.run(register))
                    await asyncio.sleep(0)
                    self.assertEqual(order, [])
                    release.set(); await asyncio.gather(hot, cold)
                    self.assertEqual(order, ['use', 'register'])
                    self.assertIn(keys[0], d.prefixes); self.assertNotIn(keys[1], d.prefixes)
                finally:
                    release.set(); server.executor.shutdown(wait=True)
        asyncio.run(run())


if __name__ == '__main__':
    torch.set_num_threads(2)
    unittest.main(verbosity=2)
