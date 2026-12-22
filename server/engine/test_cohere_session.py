"""Cohere's chunks, the per-stream session and the encoder buckets, with the real Transcribe 2
processor (no GPU, no weights). Run in the engine image with the pinned Cohere processor cached:
`HF_HOME=<cache> HF_HUB_OFFLINE=1 python test_cohere_session.py`.

A stand-in graph answers each chunk with a word that names the chunk's frames, its language and
whether a draft came along, so a text shows exactly which audio was decoded.
"""
import unittest
from unittest.mock import patch

import numpy as np
import torch
from transformers import AutoProcessor

from operator_server import cohere_features, models
from operator_server.cohere_graph import ENCODER_FRAMES, GraphedCohere
from operator_server.common import Cancelled, Draft

RATE = models.RATE
EOS, PAD = 3, 2


class StandInGraph:
    """GraphedCohere.generate's contract. The answer is one word made of the chunk's frame count
    and a checksum of its features, so other audio gives another text."""

    def __init__(self, processor, language_ids):
        self.processor, self.language_ids = processor, language_ids
        self.calls = []  # (frames, prompt, limit, draft) per decoded chunk
        self.passes = self.ties = 0

    def word(self, features):
        return f" c{features.shape[1]}x{int(features.float().abs().sum().item() * 10) % 9973}"

    def generate(self, features, mask, prompt, max_new, draft=None):
        self.calls.append((features.shape[1], tuple(prompt), max_new, None if draft is None else list(draft)))
        tokens = self.processor.tokenizer.encode(self.word(features), add_special_tokens=False)
        if prompt[-1] not in self.language_ids:  # Automatic: the model writes the language first
            tokens = [self.processor.tokenizer.convert_tokens_to_ids("<|nl|>")] + tokens
        return tokens


class StandInCohere:
    """transformers' `generate` for a chunk the graphs cannot hold."""

    def __init__(self, graph):
        self.graph, self.calls = graph, 0

    def generate(self, input_features, attention_mask, decoder_input_ids, max_new_tokens):
        self.calls += 1
        rows = [prompt + self.graph.processor.tokenizer.encode(" eager", add_special_tokens=False) + [EOS, PAD, PAD]
                for prompt in decoder_input_ids.tolist()]
        return torch.tensor(rows)


def speech(seconds: float, seed: int = 3) -> np.ndarray:
    """Bursts of noise with quiet between them, so the energy cuts have something to find."""
    rng = np.random.default_rng(seed)
    audio = rng.standard_normal(int(seconds * RATE)).astype(np.float32) * 0.05
    at = 0
    while at < audio.size:
        loud = int(rng.uniform(0.8, 3.0) * RATE)
        quiet = int(rng.uniform(0.2, 0.9) * RATE)
        audio[at + loud:at + loud + quiet] *= 0.02
        at += loud + quiet
    return audio


class Session(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.processor = AutoProcessor.from_pretrained(models.COHERE.repo, revision=models.COHERE.revision)
        cls.extractor = cls.processor.feature_extractor

    def model(self):
        m = models.Models.__new__(models.Models)
        m.device = "cpu"
        m.cohere_processor = self.processor
        m.cohere_graph = StandInGraph(self.processor, set(m.language_ids))
        m.cohere = StandInCohere(m.cohere_graph)
        return m

    # MARK: Chunks

    def test_spans_are_the_extractors_chunks(self):
        for seconds in (0.5, 10, 30, 30.01, 34.99, 35, 35.01, 50, 69.9, 70.5, 97, 180):
            audio = speech(seconds, seed=int(seconds * 10))
            spans = cohere_features.chunk_spans(audio, self.extractor)
            inputs = self.processor.apply_transcription_request(audio, language="en", transcript_mode="clean")
            frames = inputs["attention_mask"].sum(-1).tolist()
            self.assertEqual([(end - start) // 160 for start, end in spans], frames, seconds)
            self.assertEqual(spans[0][0], 0)
            self.assertEqual(spans[-1][1], audio.size)
            self.assertTrue(all(a[1] == b[0] for a, b in zip(spans, spans[1:])), seconds)
            self.assertEqual(len(spans), len(inputs["audio_chunk_index"]))
            # One chunk's own features are the batch's row (the mel features do not see other chunks).
            if len(spans) > 1:
                start, end = spans[-1]
                alone = self.processor.apply_transcription_request(audio[start:end], language="en", transcript_mode="clean")
                n = alone["input_features"].shape[1]
                if n < 8:
                    continue  # a few frames: their variance is not a number, here as in the batch
                self.assertTrue(torch.allclose(alone["input_features"][0], inputs["input_features"][-1, :n], atol=1e-4))
                self.assertEqual(alone["attention_mask"][0].tolist(), inputs["attention_mask"][-1, :n].tolist())

    def test_a_complete_chunk_never_changes_while_the_recording_grows(self):
        audio = speech(150, seed=8)
        size = int(self.extractor.max_audio_clip_s * RATE)
        seen: dict[int, tuple[int, int]] = {}
        for end in range(20 * RATE, audio.size, 5923):  # every 0.37 s
            spans = cohere_features.chunk_spans(audio[:end], self.extractor)
            for start, stop in spans[:-1]:
                # Complete only once the samples run past its 35 s stretch (the 5 s window is closed).
                self.assertGreater(end, start + size)
                self.assertEqual(seen.setdefault(start, (start, stop)), (start, stop))
                self.assertGreaterEqual(stop - start, size - 5 * RATE)
                self.assertLessEqual(stop - start, size)
            # The open chunk starts where the last complete one ended, and is never over 35 s.
            self.assertLessEqual(spans[-1][1] - spans[-1][0], size)
            for start, stop in seen.values():
                self.assertIn((start, stop), spans)
        self.assertGreaterEqual(len(seen), 4)

    # MARK: The session

    def grow(self, m, audio, ends, language="en", session=None):
        """A pass at every length, with a session: each text must be the pass without one."""
        session = session or models.TranscribeSession()
        for end in ends:
            got = m.transcribe_auto(audio[:end], language, session=session)
            fresh = self.model()
            self.assertEqual(got, fresh.transcribe_auto(audio[:end], language), end)
        return session

    def test_complete_chunks_are_kept_and_the_open_one_is_decoded_again(self):
        audio = speech(100)
        m = self.model()
        calls = m.cohere_graph.calls
        session = self.grow(m, audio, [20 * RATE])
        self.assertEqual((len(calls), session.decoded, session.reused), (1, 1, 0))
        self.assertIsNone(calls[0][3])
        self.grow(m, audio, [50 * RATE], session=session)   # two chunks now: both decoded
        self.assertEqual((len(calls), session.decoded, session.reused), (3, 2, 0))
        self.assertIsNotNone(calls[1][3])                   # the first chunk: the 20 s pass's tokens as draft
        self.grow(m, audio, [60 * RATE], session=session)   # the first chunk is kept
        self.assertEqual((len(calls), session.decoded, session.reused), (4, 1, 1))
        self.assertIsNotNone(calls[3][3])                   # the open chunk's draft
        self.grow(m, audio, [60 * RATE], session=session)   # the same audio again: the open chunk still runs
        self.assertEqual((len(calls), session.decoded, session.reused), (5, 1, 1))
        self.grow(m, audio, [audio.size], session=session)
        # Only the first chunk was complete before: every chunk after it is decoded.
        self.assertEqual((session.reused, session.decoded), (1, len(cohere_features.chunk_spans(audio, self.extractor)) - 1))

    def test_extra_samples_and_quiet_final_words_reach_the_model(self):
        audio = speech(48)
        quiet = (np.random.default_rng(5).standard_normal(RATE // 2) * 1e-4).astype(np.float32)
        longer = np.concatenate([audio, quiet])
        m = self.model()
        session = self.grow(m, longer, [audio.size])
        before = len(m.cohere_graph.calls)
        for end in (audio.size + 1, audio.size + 159, audio.size + 160, longer.size):
            self.grow(m, longer, [end], session=session)
            self.assertEqual(m.cohere_graph.calls[-1][0], (end - cohere_features.chunk_spans(longer[:end], self.extractor)[-1][0]) // 160 + 1)
        self.assertEqual(len(m.cohere_graph.calls), before + 4)  # the open chunk, on the exact audio each time
        self.assertEqual(session.reused, 1)

    def test_a_kept_chunk_needs_its_exact_samples_language_mode_and_limit(self):
        audio = speech(80)
        spans = cohere_features.chunk_spans(audio, self.extractor)
        self.assertEqual(len(spans), 3)
        m = self.model()
        session = self.grow(m, audio, [audio.size])
        self.assertEqual((session.decoded, session.reused), (3, 0))
        self.grow(m, audio, [audio.size], session=session)
        self.assertEqual((session.decoded, session.reused), (1, 2))
        # One sample of a complete chunk differs.
        changed = audio.copy()
        changed[spans[1][0] + 7] += 1e-3
        got = m.transcribe_auto(changed, "en", session=session)
        self.assertEqual(got, self.model().transcribe_auto(changed, "en"))
        self.assertEqual((session.decoded, session.reused), (2, 1))
        # Another language: nothing is kept, and no draft crosses.
        calls = len(m.cohere_graph.calls)
        self.grow(m, changed, [changed.size], language="de", session=session)
        self.assertEqual((session.decoded, session.reused), (3, 0))
        self.assertTrue(all(call[3] is None for call in m.cohere_graph.calls[calls:]))
        # Another transcript mode.
        m.transcribe_auto(changed, "de", "verbatim", session=session)
        self.assertEqual((session.decoded, session.reused), (3, 0))
        m.transcribe_auto(changed, "de", "verbatim", session=session)
        self.assertEqual((session.decoded, session.reused), (1, 2))
        # Another token limit.
        for chunk in session.complete.values():
            chunk.limit += 1
        m.transcribe_auto(changed, "de", "verbatim", session=session)
        self.assertEqual((session.decoded, session.reused), (3, 0))

    def test_automatic_keeps_later_chunks_and_drafts_across_the_language_token(self):
        audio = speech(80)
        m = self.model()
        session = models.TranscribeSession()
        text, language = m.transcribe_auto(audio, None, session=session)
        self.assertEqual((text, language), self.model().transcribe_auto(audio, None))
        self.assertEqual(language, "nl")
        calls = len(m.cohere_graph.calls)
        # The same recording with the language set: the first chunk's prompt differs (decoded
        # again, drafted from the Automatic pass), the complete second chunk is kept.
        self.assertEqual(m.transcribe_auto(audio, "nl", session=session), self.model().transcribe_auto(audio, "nl"))
        self.assertEqual((session.decoded, session.reused), (2, 1))
        first = m.cohere_graph.calls[calls]
        self.assertEqual(first[1][-1], self.processor.tokenizer.convert_tokens_to_ids("<|nl|>"))
        self.assertIsNotNone(first[3])

    def test_sessions_do_not_share(self):
        a, b = speech(80, seed=1), speech(80, seed=2)
        m = self.model()
        one, two = models.TranscribeSession(), models.TranscribeSession()
        for end in (40 * RATE, 60 * RATE, 80 * RATE):
            self.assertEqual(m.transcribe_auto(a[:end], "en", session=one), self.model().transcribe_auto(a[:end], "en"))
            self.assertEqual(m.transcribe_auto(b[:end], "en", session=two), self.model().transcribe_auto(b[:end], "en"))
        self.assertEqual((one.reused, two.reused), (1, 1))
        self.assertEqual((len(one.complete), len(two.complete)), (2, 2))
        # The other recording through a session: nothing of it matches.
        self.assertEqual(m.transcribe_auto(b, "en", session=one), self.model().transcribe_auto(b, "en"))
        self.assertEqual((one.decoded, one.reused), (3, 0))
        # No session: nothing is kept or drafted.
        calls = len(m.cohere_graph.calls)
        m.transcribe_auto(a, "en")
        self.assertEqual(len(m.cohere_graph.calls), calls + 3)
        self.assertTrue(all(call[3] is None for call in m.cohere_graph.calls[calls:]))

    def test_a_cancelled_pass_keeps_what_it_decoded(self):
        audio = speech(110)
        m = self.model()
        stop = {"after": 2}

        def cancelled():
            stop["after"] -= 1
            return stop["after"] < 0

        session = models.TranscribeSession(cancelled)
        with self.assertRaises(Cancelled):
            m.transcribe_auto(audio, "en", session=session)
        self.assertEqual(len(m.cohere_graph.calls), 2)
        self.assertEqual(len(session.complete), 2)
        session.cancelled = None
        self.assertEqual(m.transcribe_auto(audio, "en", session=session), self.model().transcribe_auto(audio, "en"))
        self.assertEqual((session.decoded, session.reused), (2, 2))

    # MARK: Encoder buckets

    def test_buckets(self):
        self.assertEqual(ENCODER_FRAMES[-1], 3520)
        self.assertNotIn(3584, ENCODER_FRAMES)
        for frames, bucket in ((1, 256), (256, 256), (257, 512), (2048, 2048), (2049, 3520), (3501, 3520), (3520, 3520)):
            self.assertEqual(GraphedCohere.bucket(frames), bucket)
        self.assertIsNone(GraphedCohere.bucket(3521))
        # The longest chunk the extractor makes fits the top bucket.
        longest = self.processor.apply_transcription_request(speech(35), language="en", transcript_mode="clean")["input_features"].shape[1]
        self.assertEqual(longest, 3501)
        self.assertEqual({c: GraphedCohere.bucket(c) for c in (3501,)}, {3501: 3520})

    def test_each_chunk_goes_in_alone_with_its_own_frames(self):
        audio = speech(47)
        spans = cohere_features.chunk_spans(audio, self.extractor)
        m = self.model()
        m.transcribe_auto(audio, "en")
        self.assertEqual([call[0] for call in m.cohere_graph.calls], [(end - start) // 160 + 1 for start, end in spans])
        self.assertLess(m.cohere_graph.calls[1][0], 2048)  # main padded this chunk to the first one's 3,500 frames

    def test_a_chunk_over_the_top_bucket_runs_on_transformers(self):
        m = self.model()
        wide = (torch.zeros(1, ENCODER_FRAMES[-1] + 1, 128, dtype=torch.bfloat16), torch.ones(1, ENCODER_FRAMES[-1] + 1, dtype=torch.long))
        with patch.object(models.Models, "_features", return_value=wide):
            text, language = m.transcribe_auto(speech(5), "en")
        self.assertEqual((text, language), ("eager", "en"))
        self.assertEqual((m.cohere.calls, m.cohere_graph.calls), (1, []))
        fits = (torch.zeros(1, ENCODER_FRAMES[-1], 128, dtype=torch.bfloat16), torch.ones(1, ENCODER_FRAMES[-1], dtype=torch.long))
        with patch.object(models.Models, "_features", return_value=fits):
            m.transcribe_auto(speech(5), "en")
        self.assertEqual((m.cohere.calls, len(m.cohere_graph.calls)), (1, 1))

    def test_prompts_do_not_depend_on_the_audio(self):
        m = self.model()
        for language in ("en", "nl", None):
            inputs = self.processor.apply_transcription_request(speech(50), language=language, transcript_mode="clean")
            for row in inputs["decoder_input_ids"].tolist():
                self.assertEqual(row, m.cohere_prompt(language, "clean"))
        self.assertNotEqual(m.cohere_prompt("en", "clean"), m.cohere_prompt("en", "verbatim"))


class Drafts(unittest.TestCase):
    def test_draft_follows_changes(self):
        source = list(range(100, 120))
        draft = Draft(source)
        self.assertEqual(draft.next([], 5), source[:5])
        self.assertEqual(draft.next(source[:5], 100), source[5:])
        self.assertEqual(draft.next(source[:5] + [999], 3), source[6:9])          # a token changed
        self.assertEqual(draft.next(source[:5] + [999, 110], 2), source[11:13])   # tokens dropped
        self.assertEqual(draft.next(source[:5] + [999, 110, 109], 2), source[10:12])  # back a little
        self.assertEqual(draft.next(source[:5] + [999, 110, 109] + source[10:], 4), [])
        self.assertEqual(Draft([]).next([1, 2], 4), [])
        self.assertEqual(Draft(source).next([], 0), [])

    def test_draft_learns_added_from_changed(self):
        source = list(range(100, 140))
        draft = Draft(source)                      # assumes a changed token first
        self.assertEqual(draft.next(source[:3] + [7], 2), source[4:6])
        out = source[:3] + [7, 103]                # it was added: the source went on where it was
        self.assertEqual(draft.next(out, 2), source[4:6])
        self.assertEqual(draft.next(out + [104, 8], 2), source[5:7])        # so the next unknown token counts as added
        out = out + [104, 8, 106]                  # but this one was a change
        self.assertEqual(draft.next(out, 2), source[7:9])
        self.assertEqual(draft.next(out + [9], 2), source[8:10])            # and the next counts as changed
        added = Draft(source, added=True)
        self.assertEqual(added.next(source[:3] + [7], 2), source[3:5])
        self.assertEqual(added.next(source[:3] + [7, 8], 2), source[3:5])   # two added in a row
        self.assertEqual(added.next(source[:3] + [7, 8, 103], 2), source[4:6])


if __name__ == "__main__":
    unittest.main(verbosity=2)
