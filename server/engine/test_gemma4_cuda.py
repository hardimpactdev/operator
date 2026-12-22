"""Opt-in Gemma checks. Run in the engine image with the pinned E2B cache and a free GPU.

    HF_HUB_OFFLINE=1 python test_gemma4_cuda.py

Load only the cleanup model. Never connect to the running server or use a user's dictionary.
"""
import os
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import torch

from operator_server import cleanup_text, mobile_cleanup, mobile_layout, models
from operator_server.gemma4_graph import TAIL_KEEP, TAIL_TOKENS

# Plain sentences a rewrite mostly copies (synthetic: no dictation of anyone).
SENTENCES = [
    "The build is ready for release.",
    "Um, so we should, uh, ship it today.",
    "Kun je de server morgen opnieuw starten voordat de klant belt?",
    "I think we need three things: a new login page, a faster search and a way to export the data.",
    "Please send the report to the whole team before Friday, and ask them to read the second chapter first, "
    "because that part explains why the old numbers were wrong and what we changed to fix them this quarter.",
    "We moved the meeting to Thursday at ten, the room on the second floor is booked, coffee is ordered, and the "
    "slides are in the shared folder, so everyone can look at them tonight, write down what is not clear, and bring "
    "those questions tomorrow, when we go through the plan page by page, start with the budget, then the schedule, "
    "then the open risks, and end with who does what before the end of the month, so nothing is left without an "
    "owner, nobody has to guess what comes next, and we can tell the client on Monday that the work is on track, "
    "the invoice for the first part can go out, and the second part starts the week after, as soon as the new "
    "designs are approved and the test server has the data we asked for in the last call.",
]
NOTES = [
    "So let's see how this works. I'll give you a short shopping list. I want three apples, four bananas and three oranges. "
    "After that we need to call the plumber about the kitchen sink. He said he can come on Tuesday or Wednesday.",
    "Morgen moeten we drie dingen doen. Eerst de auto naar de garage brengen. Dan boodschappen halen voor het weekend. "
    "En daarna de kamer opruimen voordat de gasten komen. Vergeet niet om de sleutels mee te nemen.",
    "The release went out this morning. Two customers reported a slow dashboard. We traced it to the new chart query. "
    "A fix is ready and waits for review. If the review is done today we ship it tonight.",
]


class GemmaCUDA(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        torch.set_num_threads(2)
        # Bound this test process's allocator while the production service stays online.
        torch.cuda.set_per_process_memory_fraction(float(os.environ.get("OPERATOR_TEST_GPU_FRACTION", "0.34")))
        cls.decider = models.Decider(models.GEMMA4_E2B, "cuda")
        cls.decider.warm_up()
        cls.prompt = mobile_cleanup.Qwen(cls.decider)
        cls.models = SimpleNamespace(decider=lambda key: cls.decider)
        cls.captured = len(cls.decider.graph.graphs)

    def tearDown(self):
        self.assertEqual(len(self.decider.graph.graphs), self.captured, "a graph was captured during a call")

    def older(self, *args):
        """The rewrite on the passes from before the one-pass `tail` (key/value passes, then verify passes)."""
        with patch.object(models, "GEMMA_TAIL", False):
            return self.decider.rewrite(*args)

    def test_mac_token_contract(self):
        # PromptTokens.special sends ChatML key names even with GemmaTokenizer.
        tokens = self.decider.tokens()
        self.assertEqual(tokens["<|im_start|>"], 105)
        self.assertEqual(tokens["<|im_end|>"], 106)
        self.assertEqual([tokens[d] for d in "0123456789"],
                         [236771, 236770, 236778, 236800, 236812, 236810, 236825, 236832, 236828, 236819])
        for prefix in (self.prompt.decision_prefix(), self.prompt.rewrite_prefix("")):
            self.assertEqual(prefix[:2], [self.decider.tokenizer.bos_token_id, 105])
        self.assertNotIn(106, self.prompt.encode("Say <turn|> literally."))

    @torch.inference_mode()
    def test_draft_rejection_and_prefix_isolation(self):
        d, q = self.decider, self.prompt
        source = "The build is ready for release."
        prefix, ids = q.rewrite_prefix(""), q.rewrite_input(source, "", [])
        tokens, stop = q.encode(source), [q.tok_end, q.end_of_text]
        digest = d.add_prefix(prefix)
        greedy = d.rewrite(digest, ids, 32, stop)
        self.assertEqual(q.tokenizer.decode(greedy), source)
        # Compare with the pinned transformers forward, independent of graph replay.
        eager = d.model(torch.tensor([prefix + ids], device=d.device), logits_to_keep=1).logits[0, -1]
        fast = d.graph.run(ids, d.graph.begin(digest))[0]
        self.assertEqual(int(fast.argmax()), int(eager.argmax()))
        self.assertGreater(torch.nn.functional.cosine_similarity(eager.float(), fast.float(), dim=0).item(), .99)
        for draft in (tokens, tokens + stop[:1], [q.tok_start] * 31, tokens[:3] + [q.tok_start] * 8):
            for limit in (1, 3, 7, 32):
                self.assertEqual(d.rewrite(digest, ids, limit, stop, [draft]), greedy[:limit])
        for length in (510, 1022, 1530, 2014):
            other = d.add_prefix((q.bos + tokens * 500)[:length])
            answer = d.rewrite(other, tokens[:1], 24, stop, [tokens * 4])
            self.assertEqual(d.rewrite(other, tokens[:1], 24, stop, [tokens * 4]), answer)
            self.assertEqual(d.rewrite(digest, ids, 32, stop), greedy)

    # MARK: The one-pass rewrite

    def rewrite_call(self, sentence, reference=""):
        d, q = self.decider, self.prompt
        digest = d.add_prefix(q.rewrite_prefix(reference))
        tokens, stop = q.encode(sentence), [q.tok_end, q.end_of_text]
        return digest, q.rewrite_input(sentence, "", []), min(512, len(tokens) * 2 + 32), stop, tokens

    def test_one_pass_rewrite_gives_the_older_passes_tokens(self):
        d, q = self.decider, self.prompt
        self.assertTrue(d.tail)
        for sentence in SENTENCES:
            digest, ids, limit, stop, tokens = self.rewrite_call(sentence)
            draft = tokens + stop[:1]
            want = self.older(digest, ids, limit, stop, [draft])
            self.assertGreater(len(want), 3)
            calls = d.tail_calls
            for width in (None, 128, 64, 32, 16, 8, 1):
                self.assertEqual(d.rewrite(digest, ids, limit, stop, [draft], width), want, f"width {width}: {sentence[:30]}")
            self.assertEqual(d.tail_calls, calls + 7)
            drafts = {
                "the reply itself": want + stop[:1],
                "a start": draft[: len(draft) // 3],
                "wrong at the first": [q.tok_start] + draft[1:],
                "wrong in the middle": draft[: len(draft) // 2] + [q.tok_start] + draft[len(draft) // 2 + 1:],
                "wrong everywhere": [q.tok_start] * len(draft),
                "a token dropped": draft[: len(draft) // 2] + draft[len(draft) // 2 + 1:],
                "the stop first": stop[:1] + draft,
                "longer": draft[:-1] + tokens + stop[:1],
            }
            for name, other in drafts.items():
                self.assertEqual(d.rewrite(digest, ids, limit, stop, [other]), want, f"draft {name}: {sentence[:30]}")
            for cut in (1, 2, 5, len(want) - 1, len(want), len(want) + 1):
                if cut >= 1:
                    self.assertEqual(d.rewrite(digest, ids, cut, stop, [draft]), want[:cut], f"limit {cut}")
            with self.assertRaises(ValueError):
                d.rewrite(digest, ids, limit, stop, [draft], 129)
            with self.assertRaises(ValueError):
                d.rewrite(digest, ids, limit, stop, [draft], 0)

    def test_drafts_of_128_tokens_go_through_one_pass(self):
        d, q = self.decider, self.prompt
        digest, ids, limit, stop, tokens = self.rewrite_call(SENTENCES[-1])
        self.assertGreater(len(tokens), 140)
        want = self.older(digest, ids, limit, stop, [tokens + stop[:1]])
        self.assertGreater(len(want), 128)
        with patch.object(models, "GEMMA_TIE_GAP", 0.0):  # so a close call does not hide the pass
            d.trace = []
            got = d.rewrite(digest, ids, limit, stop, [want + stop[:1]])
            trace, d.trace = d.trace, None
        self.assertEqual(len(trace[0][0]), 129)  # 128 drafted tokens kept, and the token after them
        self.assertLessEqual(len(trace), 3)
        self.assertEqual(len(got), len(want))
        # With the guard on, the tokens are the older passes' whatever the gaps.
        self.assertEqual(d.rewrite(digest, ids, limit, stop, [want + stop[:1]]), want)
        self.assertEqual(max(TAIL_KEEP), 129)

    @torch.inference_mode()
    def test_tail_pass_against_transformers_across_the_sliding_window(self):
        d, q, graph = self.decider, self.prompt, self.decider.graph
        self.assertEqual(graph.window, 512)
        tokens = q.encode(SENTENCES[4])
        compared = close = 0
        # Prefix lengths around the 512-position window (a query at 512 no longer reads slot 0)
        # and in each key/value bucket; 16 to 64 read positions per pass.
        for length in (64, 440, 479, 495, 505, 509, 510, 511, 512, 513, 514, 530, 600, 1019, 1024, 1500):
            for keep in (17, 33, 64):
                prefix = (q.bos + tokens * 500)[:length]
                window = (tokens * 5)[7:7 + keep + 9]
                digest = d.add_prefix(prefix)
                start = graph.begin(digest)
                choices, gaps = graph.tail(window, start, keep)
                eager = d.model(torch.tensor([prefix + window], device=d.device), logits_to_keep=keep).logits[0]
                want = eager.argmax(-1).tolist()
                # The same pass with the sliding layers on the whole bucket instead of the gathered window.
                size, read, n = graph._tail_shape(len(window), keep, start)
                graph.ids[:size].copy_(torch.tensor(window + [0] * (size - len(window))))
                graph.start.fill_(start)
                graph.rel.fill_(len(window) - keep)
                graph.gather = False
                try:
                    graph._tail(size, read, n)  # without a graph: the captured one gathers
                finally:
                    graph.gather = True
                whole = graph.choices[:keep].tolist()
                for index in range(keep):
                    compared += 1
                    if gaps[index] < 0.5:
                        close += 1  # two logits within rounding of each other: any pass may pick either
                        continue
                    self.assertEqual(choices[index], want[index], f"prefix {length}, read {keep}, position {start + len(window) - keep + index}")
                    self.assertEqual(choices[index], whole[index], f"gathered window, prefix {length}")
                d.prefixes.pop(digest, None)
                d.prefix_lengths.pop(digest, None)
                graph.forget(digest)
        self.assertGreater(compared, 1500)
        self.assertLess(close, compared // 5)

    def test_tail_shapes(self):
        graph = self.decider.graph
        self.assertEqual(sum(key[0] == "tail" for key in graph.graphs), 11)
        for T, keep, start in ((1, 1, 500), (8, 8, 100), (40, 17, 447), (300, 129, 447), (383, 129, 1000), (512, 1, 1), (10, 5, 2016)):
            shape = graph._tail_shape(T, keep, start)
            self.assertIsNotNone(shape, (T, keep, start))
            size, read, n = shape
            self.assertIn(("tail", size, read, n), graph.graphs)
            self.assertGreaterEqual(size, T - keep + read)
            self.assertLessEqual(start + size, n)
        # No pass: too many read positions, too many tokens, or past the buffers' end.
        self.assertIsNone(graph._tail_shape(200, 130, 100))
        self.assertIsNone(graph._tail_shape(513, 1, 100))
        self.assertIsNone(graph._tail_shape(100, 10, 2000))
        self.assertIsNone(graph.tail([5] * 10, 2036, 3))
        self.assertEqual(TAIL_TOKENS[-1] - TAIL_KEEP[-1], models.TAIL_HEAD)
        self.assertEqual(models.TAIL_DRAFTS[-1], models.DRAFT_WIDTH)

    # MARK: Constrained choices

    @torch.inference_mode()
    def test_the_sliced_output_layer_gives_the_whole_layers_logits(self):
        d, q, graph = self.decider, self.prompt, self.decider.graph
        digits = [q.special[str(n)] for n in range(10)]
        digest = d.add_prefix(q.decision_prefix())
        compared = 0
        for app, text, items, answers, notes, *before in cleanup_text.DECISION_EXAMPLES:
            ids = q.encode(cleanup_text.decision_user(text, items, app, notes, before[0] if before else "")) + q.assistant()
            forced = [{"forced": q.encode(cleanup_text.answer_prefix(i)), "allowed": digits[:min(len(item[2]), 9) + 1]}
                      for i, item in enumerate(items)]
            position = graph.begin(digest)
            step = list(ids)
            for item, answer in zip(forced, answers):
                step = step + item["forced"]
                for allowed in (item["allowed"], digits, digits[::-1], [digits[3]], list(range(1000, 1016))):
                    whole = graph.run(step, position)[0][allowed].clone()
                    sliced = graph.pick(step, position, allowed)
                    self.assertTrue(torch.equal(whole, sliced), f"{text[:30]}: {whole.float().tolist()} != {sliced.float().tolist()}")
                    self.assertEqual(whole.float().softmax(-1).tolist(), sliced.float().softmax(-1).tolist())
                    compared += len(allowed)
                position += len(step)
                step = [item["allowed"][answer]]
            with patch.object(models, "GEMMA_TAIL", False):
                want = d.decide(digest, ids, forced, cleanup_text.THRESHOLD)
            self.assertEqual(d.decide(digest, ids, forced, cleanup_text.THRESHOLD), want)  # choices and probabilities
        self.assertGreater(compared, 500)
        self.assertIsNone(graph.pick([5], graph.begin(digest), list(range(17))))  # more than a pick holds: `run`
        many = [{"forced": [], "allowed": list(range(2000, 2020))}]
        with patch.object(models, "GEMMA_TAIL", False):
            want = d.decide(digest, [5, 6], many, 0.3)
        self.assertEqual(d.decide(digest, [5, 6], many, 0.3), want)

    # MARK: Soak

    def test_alternating_cleanup_message_and_note_layout(self):
        d, graph = self.decider, self.decider.graph
        settings = mobile_cleanup.Settings(["Operator", "Orbit"])
        first = {}
        rounds = int(os.environ.get("OPERATOR_TEST_SOAK_ROUNDS", "8"))
        eager, reserved = graph.eager_runs, None
        for round_ in range(rounds):
            for index, text in enumerate(NOTES + SENTENCES):
                language = "nl" if index == 1 or "server morgen" in text else "en"
                cleaned = mobile_cleanup.clean(self.models, text, language, settings)
                got = (cleaned, mobile_layout.lay(self.models, cleaned, language, style="message"),
                       mobile_layout.lay(self.models, cleaned, language, style="note"))
                self.assertEqual(first.setdefault(index, got), got, f"round {round_}, text {index}")
            if round_ == 0:
                torch.cuda.empty_cache()
                reserved = torch.cuda.memory_reserved()
                with patch.object(models, "GEMMA_TAIL", False):
                    for index, text in enumerate(NOTES + SENTENCES):
                        language = "nl" if index == 1 or "server morgen" in text else "en"
                        cleaned = mobile_cleanup.clean(self.models, text, language, settings)
                        older = (cleaned, mobile_layout.lay(self.models, cleaned, language, style="message"),
                                 mobile_layout.lay(self.models, cleaned, language, style="note"))
                        self.assertEqual(older, first[index], f"the older passes give other text for {index}")
        self.assertEqual(graph.eager_runs, eager, "a pass ran without a captured graph")
        self.assertLessEqual(torch.cuda.memory_reserved(), reserved + (64 << 20), "GPU memory grew")
        self.assertGreater(d.tail_calls, rounds * len(NOTES))


if __name__ == "__main__":
    unittest.main(verbosity=2)
