"""Models.transcribe's CUDA-graph path with the real Transcribe 2 processor (no GPU, no weights).

GraphedCohere.generate returns only the new tokens; the processor's `decode` (with the
`audio_chunk_index` it always returns) reads each row's language from the decoder prompt, so the
fast path must put the prompt back in front. On Automatic the prompt leaves out <|unklang|>
and the model's first token is the language (`transcribe_auto` returns it). A stand-in graph,
and a stand-in model for the eager path, answer with fixed transcript tokens. Run in the engine image with the pinned Cohere processor cached:
`HF_HOME=<cache> HF_HUB_OFFLINE=1 python test_cohere_fast_path.py`.
"""
import unittest
from unittest.mock import patch

import numpy as np
import torch
from transformers import AutoProcessor

from operator_server import models


class StandInGraph:
    """GraphedCohere.generate's contract: greedy tokens after `prompt`, without the end token. A
    prompt without a language token (Automatic) gets the model's language token `spoken` first."""

    def __init__(self, tokens, spoken, language_ids):
        self.tokens, self.spoken, self.language_ids = tokens, spoken, language_ids
        self.calls = []
        self.drafts = []
        self.limits = []

    def answer(self, prompt):
        self.calls.append(list(prompt))
        if prompt[-1] in self.language_ids:
            return list(self.tokens)
        return ([self.spoken] if self.spoken is not None else []) + list(self.tokens)

    def generate(self, features, mask, prompt, max_new, draft=None):
        self.drafts.append(draft)
        self.limits.append(max_new)
        return self.answer(prompt)


class StandInCohere:
    """The eager path's `generate`: each row as prompt + new tokens + end token, padded."""

    def __init__(self, graph):
        self.graph = graph

    def generate(self, input_features, attention_mask, decoder_input_ids, max_new_tokens):
        assert len(input_features) == len(decoder_input_ids)
        rows = [prompt + self.graph.answer(prompt) + [EOS] for prompt in decoder_input_ids.tolist()]
        width = max(map(len, rows))
        return torch.tensor([row + [PAD] * (width - len(row)) for row in rows])


PAD = 2
EOS = 3


class CohereFastPath(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.processor = AutoProcessor.from_pretrained(models.COHERE.repo, revision=models.COHERE.revision)
        cls.tokens = cls.processor.tokenizer.convert_tokens_to_ids

    def run_model(self, seconds, language, spoken="nl", graphs=True):
        """(text, language) and the decoder prompts, as tokens, of each chunk decoded."""
        m = models.Models.__new__(models.Models)
        m.device = "cpu"
        m.cohere_processor = self.processor
        words = self.processor.tokenizer.encode(" hello world", add_special_tokens=False)
        graph = StandInGraph(words, self.tokens(f"<|{spoken}|>") if spoken else None, set(m.language_ids) | {self.tokens("<|unklang|>")})
        m.cohere_graph = graph
        m.cohere = StandInCohere(graph)
        audio = np.random.default_rng(1).standard_normal(int(seconds * models.RATE)).astype(np.float32) * 0.01
        with patch.object(models, "GRAPHS", graphs):
            result = m.transcribe_auto(audio, language)
        return result, [self.processor.tokenizer.convert_ids_to_tokens(c) for c in graph.calls]

    def test_one_chunk_in_a_fixed_language(self):
        (text, language), calls = self.run_model(1, "en")
        self.assertEqual((text, language), ("hello world", "en"))
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][-1], "<|en|>")

    def test_automatic_returns_the_language_the_model_wrote(self):
        for graphs in (True, False):
            for given in (None, "auto", ""):
                (text, language), calls = self.run_model(1, given, graphs=graphs)
                self.assertEqual((text, language), ("hello world", "nl"))
                # One pass: the prompt ends before the language token, which the model writes.
                self.assertEqual(len(calls), 1)
                self.assertEqual(calls[0][-1], "<|clean|>")

    def test_region_codes_name_the_language(self):
        (_, language), calls = self.run_model(1, "en-US")
        self.assertEqual(language, "en")
        self.assertEqual(calls[0][-1], "<|en|>")

    def test_long_audio_joins_its_chunks(self):
        (text, _), calls = self.run_model(50, "en")
        self.assertGreater(len(calls), 1)
        self.assertEqual(text, " ".join(["hello world"] * len(calls)))

    def test_automatic_long_audio_keeps_the_first_chunks_language(self):
        for graphs in (True, False):
            (text, language), calls = self.run_model(50, None, graphs=graphs)
            self.assertEqual(language, "nl")
            self.assertEqual(len(calls), 2)
            self.assertEqual(calls[0][-1], "<|clean|>")
            self.assertEqual(calls[1][-1], "<|nl|>")
            self.assertEqual(text, "hello world hello world")

    def test_chinese_chunks_join_without_a_space(self):
        # The joiner depends on the prompt's language, which only the prompt carries.
        (text, _), calls = self.run_model(50, "zh")
        self.assertEqual(text, "hello world" * len(calls))

    def test_automatic_chinese_joins_without_a_space(self):
        (text, language), calls = self.run_model(50, None, spoken="zh")
        self.assertEqual(language, "zh")
        self.assertEqual(text, "hello world" * len(calls))

    def test_no_language_token_falls_back_to_unklang(self):
        for graphs in (True, False):
            (text, language), calls = self.run_model(1, None, spoken=None, graphs=graphs)
            self.assertEqual((text, language), ("hello world", "auto"))
            self.assertEqual([c[-1] for c in calls], ["<|clean|>", "<|unklang|>"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
