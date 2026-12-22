"""The stream's work at pauses (`live: false`), end to end on a real socket, without a GPU.

The real `Models.transcribe_auto` and Transcribe 2 processor run with a stand-in graph that
answers each chunk with a word naming its exact frames and samples (test_cohere_session.py), so
the result shows which audio was decoded. Run in the engine image with the pinned Cohere
processor cached: `HF_HUB_OFFLINE=1 python test_stream_workahead.py`.
"""
import asyncio
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace

import aiohttp
import numpy as np
from transformers import AutoProcessor

from operator_server import mobile_cleanup as cleanup, mobile_layout as layout, models, openai_api
from operator_server.common import Cancelled
from operator_server.platform import DeviceClient
from operator_server.server import Dictations
from test_cohere_session import StandInCohere, StandInGraph
from test_mobile_cleanup import Models as CleanupModels
from test_mobile_layout import Models as LayoutModels

RATE = 16000


def talk(seconds: float, seed: int = 1) -> np.ndarray:
    """0.3 s syllables with 0.1 s gaps, so the speech gate hears a voice, not a hum."""
    audio = (np.random.default_rng(seed).standard_normal(int(seconds * RATE)) * 1600).astype("<i2")
    audio.reshape(-1, 6400)[:, 4800:] = 0
    return audio


def quiet(seconds: float) -> np.ndarray:
    return np.zeros(int(seconds * RATE), dtype="<i2")


def faint(seconds: float) -> np.ndarray:
    """Far under the speech gate: a word too quiet to arm a pause."""
    return (np.random.default_rng(9).standard_normal(int(seconds * RATE)) * 3).astype("<i2")


def as_float(pcm: np.ndarray) -> np.ndarray:
    return pcm.astype(np.float32) * (1 / 32768)


class StreamModels(CleanupModels):
    """The cleanup test's decider with the real Cohere path on a stand-in graph."""

    def __init__(self, processor):
        super().__init__()
        m = models.Models.__new__(models.Models)
        m.device = "cpu"
        m.cohere_processor = processor
        m.cohere_graph = StandInGraph(processor, set(m.language_ids))
        m.cohere = StandInCohere(m.cohere_graph)
        self.cohere = m
        self.passes = []    # (samples, language) per whole-recording pass
        self.sessions = []

    def transcribe_auto(self, audio, language, mode="clean", session=None):
        self.passes.append((audio.size, language))
        return self.cohere.transcribe_auto(audio, language, mode, session)

    def transcribe_session(self, cancelled=None):
        self.sessions.append(models.TranscribeSession(cancelled))
        return self.sessions[-1]


CALL_SECONDS = .25  # what the test's `run` reports for every model call


class History:
    """The platform's transcript history: what `remember` hands it."""

    def __init__(self):
        self.rows = []

    def add_transcript(self, device_id, text, language=None, audio_seconds=None, transcription_seconds=None):
        self.rows.append(SimpleNamespace(device=device_id, text=text, language=language, audio=audio_seconds, seconds=transcription_seconds))


class WorkAhead(unittest.IsolatedAsyncioTestCase):
    @classmethod
    def setUpClass(cls):
        cls.processor = AutoProcessor.from_pretrained(models.COHERE.repo, revision=models.COHERE.revision)

    async def asyncSetUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.models = StreamModels(self.processor)
        self.block = False
        self.started, self.release = asyncio.Event(), asyncio.Event()
        self.failed = []
        users = {"a": DeviceClient(1, "Phone", 11, "A", "Team"), "b": DeviceClient(2, "Phone", 22, "B", "Team")}

        async def identify(token):
            return users.get(token)

        async def run(fn, *args):
            if self.block and fn is cleanup.clean:
                self.started.set()
                await self.release.wait()
            try:
                return fn(*args), CALL_SECONDS
            except Cancelled:
                raise
            except Exception as error:
                self.failed.append(error)
                raise

        self.history = History()
        server = SimpleNamespace(clients=SimpleNamespace(data=Path(self.tmp.name)), models=self.models, identify=identify,
                                 run=run, seen=lambda *a, **k: None, dictations=Dictations(), platform=self.history)
        runner = await openai_api.start(server, "127.0.0.1", 0)
        self.addAsyncCleanup(runner.cleanup)
        self.url = f"http://127.0.0.1:{runner.addresses[0][1]}/v1/stream"
        self.http = aiohttp.ClientSession()
        self.addAsyncCleanup(self.http.close)

    def expected(self, pcm: np.ndarray, language="en") -> str:
        """The text of a plain pass over the whole recording, cleaned as the stream cleans it."""
        fresh = StreamModels(self.processor)
        text, language = fresh.cohere.transcribe_auto(as_float(pcm), language)
        settings = cleanup.Settings([], profanity=cleanup.PROFANITY)
        return cleanup.finish(cleanup.clean(fresh, text, language, settings), True, language, settings)

    async def passes(self, count: int) -> None:
        for _ in range(400):
            if len(self.models.passes) >= count:
                await asyncio.sleep(0.05)  # the pass's cleanup
                return
            await asyncio.sleep(0.02)
        self.fail(f"{len(self.models.passes)} passes, expected {count}")

    async def dictate(self, parts, extra=None, stop=None, who="a", wait=True):
        """Sends each part and waits for its pause pass; then `extra` and the stop."""
        sent = np.zeros(0, dtype="<i2")
        before = len(self.models.passes)
        async with self.http.ws_connect(self.url, headers={"Authorization": who}) as ws:
            await ws.receive_json()
            await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en"})
            for index, part in enumerate(parts):
                await ws.send_bytes(part.tobytes())
                sent = np.concatenate([sent, part])
                if wait:
                    await self.passes(before + index + 1)
            if extra is not None:
                await ws.send_bytes(extra.tobytes())
                sent = np.concatenate([sent, extra])
            await ws.send_json({"type": "stop", "samples": sent.size, **(stop or {})})
            result = await ws.receive_json(timeout=10)
            self.assertEqual(result["type"], "result", result)
            return result, sent

    PARTS = (20, 20, 10)

    def parts(self, seed=1):
        return [np.concatenate([talk(seconds, seed + i), quiet(0.5)]) for i, seconds in enumerate(self.PARTS)]

    async def test_pauses_past_30_seconds_prepare_and_the_stop_reuses_them(self):
        result, sent = await self.dictate(self.parts())
        sizes = np.cumsum([int((seconds + 0.5) * RATE) for seconds in self.PARTS]).tolist()
        self.assertEqual(self.models.passes, [(size, "en") for size in sizes])  # none at the stop
        self.assertGreater(sizes[1], 30 * RATE)
        self.assertEqual(result["text"], self.expected(sent))
        session, = self.models.sessions
        self.assertEqual((session.reused, session.decoded), (1, 1))  # the last pause: the first chunk was kept
        self.assertEqual(len(self.models.cohere.cohere_graph.calls), 1 + 2 + 1)
        self.assertEqual(self.failed, [])

    async def test_samples_after_the_last_pause_are_decoded_at_the_stop(self):
        parts = self.parts()
        stale = self.expected(np.concatenate(parts))
        result, sent = await self.dictate(parts, extra=faint(0.3))
        self.assertEqual(self.models.passes[-1], (sent.size, "en"))
        self.assertEqual(len(self.models.passes), 4)
        self.assertEqual(result["text"], self.expected(sent))
        self.assertNotEqual(result["text"], stale)  # the quiet end changed the last chunk's text
        session, = self.models.sessions
        self.assertEqual((session.reused, session.decoded), (1, 1))
        self.assertEqual(self.models.cohere.cohere_graph.calls[-1][0], (sent.size - session.open.start) // 160 + 1)
        self.assertIsNotNone(self.models.cohere.cohere_graph.calls[-1][3])  # drafted by the pause pass

    async def test_another_language_at_the_stop_decodes_everything_again(self):
        result, sent = await self.dictate(self.parts(), stop={"language": "de"})
        self.assertEqual(self.models.passes[-1], (sent.size, "de"))
        self.assertEqual(result["language"], "de")
        self.assertEqual(result["text"], self.expected(sent, "de"))
        session, = self.models.sessions
        self.assertEqual((session.reused, session.decoded), (0, 2))
        self.assertTrue(all(call[3] is None for call in self.models.cohere.cohere_graph.calls[-2:]))

    async def test_two_streams_at_once_keep_their_own_work(self):
        (one, sent_one), (two, sent_two) = await asyncio.gather(
            self.dictate(self.parts(1), extra=faint(0.2), who="a", wait=False),
            self.dictate(self.parts(50), extra=faint(0.4), who="b", wait=False))
        self.assertEqual(one["text"], self.expected(sent_one))
        self.assertEqual(two["text"], self.expected(sent_two))
        self.assertNotEqual(one["text"], two["text"])
        self.assertEqual(len(self.models.sessions), 2)
        a, b = self.models.sessions
        self.assertIsNot(a, b)
        self.assertTrue(all(x.samples is not y.samples for x in a.complete.values() for y in b.complete.values()))

    async def test_the_stop_does_not_wait_for_an_obsolete_pause_pass(self):
        first = np.concatenate([talk(8), quiet(0.5)])
        more = talk(4, seed=7)
        self.block = True
        sent = np.concatenate([first, more])
        async with self.http.ws_connect(self.url, headers={"Authorization": "a"}) as ws:
            await ws.receive_json()
            await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en"})
            await ws.send_bytes(first.tobytes())
            await asyncio.wait_for(self.started.wait(), timeout=5)  # the pause pass is in its cleanup call
            self.block = False
            await ws.send_bytes(more.tobytes())
            await ws.send_json({"type": "stop", "samples": sent.size})
            await asyncio.sleep(0.2)
            self.assertEqual(self.models.passes, [(first.size, "en")])  # the stop waits for the call in flight only
            self.release.set()
            result = await ws.receive_json(timeout=10)
        self.assertEqual(result["type"], "result")
        self.assertEqual(result["text"], self.expected(sent))
        self.assertEqual(self.models.passes, [(first.size, "en"), (sent.size, "en")])
        # The obsolete pass's cleanup was dropped before its model call: one rewrite, the final text's.
        self.assertEqual(len(self.models.qwen.calls), 1)
        self.assertEqual(self.failed, [])

    async def test_a_pause_pass_over_the_final_audio_is_the_stops_own_work(self):
        audio = np.concatenate([talk(8), quiet(0.5)])
        self.block = True
        async with self.http.ws_connect(self.url, headers={"Authorization": "a"}) as ws:
            await ws.receive_json()
            await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en"})
            await ws.send_bytes(audio.tobytes())
            await asyncio.wait_for(self.started.wait(), timeout=5)
            self.block = False
            await ws.send_json({"type": "stop", "samples": audio.size})
            await asyncio.sleep(0.1)
            self.release.set()
            result = await ws.receive_json(timeout=10)
        self.assertEqual(result["text"], self.expected(audio))
        self.assertEqual(self.models.passes, [(audio.size, "en")])  # decoded once
        self.assertEqual(len(self.models.qwen.calls), 1)            # cleaned once
        # The pause pass's time is the result's: one Cohere call and one cleanup call.
        self.assertAlmostEqual(result["seconds"], 2 * CALL_SECONDS)
        await self.remembered(1)
        self.assertEqual((self.history.rows[0].text, self.history.rows[0].language), (result["text"], "en"))
        self.assertAlmostEqual(self.history.rows[0].seconds, 2 * CALL_SECONDS)

    async def remembered(self, count: int) -> None:
        for _ in range(200):
            if len(self.history.rows) >= count:
                return
            await asyncio.sleep(0.01)
        self.fail(f"{len(self.history.rows)} transcripts in the history, expected {count}")

    async def test_prepared_work_reports_its_processing_time(self):
        # A pause pass that finished before the stop: the stop makes no model call, and the
        # result and the history still carry the time the work took.
        audio = np.concatenate([talk(8), quiet(0.5)])
        result, _ = await self.dictate([audio])
        self.assertEqual((self.models.passes, len(self.models.qwen.calls)), ([(audio.size, "en")], 1))
        self.assertAlmostEqual(result["seconds"], 2 * CALL_SECONDS)
        await self.remembered(1)
        self.assertAlmostEqual(self.history.rows[-1].seconds, 2 * CALL_SECONDS)
        self.assertAlmostEqual(self.history.rows[-1].audio, audio.size / RATE)
        # More samples at the stop: the pause pass is obsolete, and its time is not the result's.
        # The stop's own pass counts: Cohere on the final audio and the cleanup of its text.
        result, sent = await self.dictate([audio], extra=talk(4, seed=7))
        self.assertEqual(self.models.passes[-2:], [(audio.size, "en"), (sent.size, "en")])
        self.assertAlmostEqual(result["seconds"], 2 * CALL_SECONDS)
        await self.remembered(2)
        self.assertAlmostEqual(self.history.rows[-1].seconds, 2 * CALL_SECONDS)
        # The same text from other audio: Cohere runs again, the cleaned text is the prepared one.
        self.models.transcribe_auto = lambda audio, language, mode="clean", session=None: (self.models.passes.append((audio.size, language)), ("Send it now.", "en"))[1]
        result, sent = await self.dictate([audio], extra=faint(0.3))
        self.assertEqual(result["text"], "Send it now.")
        self.assertAlmostEqual(result["seconds"], 2 * CALL_SECONDS)  # this stop's Cohere call, and the pause's cleanup
        await self.remembered(3)
        self.assertAlmostEqual(self.history.rows[-1].seconds, 2 * CALL_SECONDS)


SENTENCES = [f"This is sentence number {i} of the note." for i in range(1, 10)]


class TextModels(LayoutModels):
    """Fixed text for any audio (Automatic gives Dutch), on the layout test's decider. `hold`
    blocks a model call in the worker thread until the test lets it go."""

    def __init__(self, hold, text=" ".join(SENTENCES)):
        super().__init__()
        self.text, self.hold, self.passes = text, hold, []
        answer = self.qwen.rewrite

        def rewrite(digest, ids, limit, stop, drafts, width=None):
            out = answer(digest, ids, limit, stop, drafts, width)
            window = "Open:\n" in self.qwen.calls[-1][1]
            hold("window" if window else "sentence")
            hold(f"window {len(self.windows())}" if window else f"sentence {len(self.sentences())}")
            return out

        self.qwen.rewrite = rewrite

    def windows(self):
        return [call for call in self.qwen.calls if "Open:\n" in call[1]]

    def sentences(self):
        return [call for call in self.qwen.calls if "Open:\n" not in call[1]]

    def transcribe_auto(self, audio, language):
        self.passes.append((audio.size, language))
        self.hold("recognition")
        return self.text, language or "nl"


class Endings(unittest.IsolatedAsyncioTestCase):
    """What a stream leaves on the GPU thread when it stops or ends while a model call runs. The
    calls run on a worker thread, as on the server, and one of them is held there."""

    @classmethod
    def setUpClass(cls):
        cls.processor = AutoProcessor.from_pretrained(models.COHERE.repo, revision=models.COHERE.revision)

    async def asyncSetUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.holding, self.entered, self.release = None, threading.Event(), threading.Event()
        self.executor = ThreadPoolExecutor(max_workers=1)
        self.addCleanup(self.executor.shutdown, True)
        self.addCleanup(self.release.set)
        self.errors = []

    def hold(self, name: str) -> None:
        if name == self.holding and not self.entered.is_set():
            self.entered.set()
            self.release.wait(10)

    async def serve(self, stream_models) -> None:
        self.models = stream_models
        loop = asyncio.get_running_loop()

        async def identify(token):
            return DeviceClient(1, "Phone", 11, "A", "Team")

        async def run(fn, *args):
            def call():
                try:
                    return fn(*args)
                except Cancelled:
                    raise
                except Exception as error:
                    self.errors.append(error)
                    raise
            return await loop.run_in_executor(self.executor, call), CALL_SECONDS

        self.history = History()
        server = SimpleNamespace(clients=SimpleNamespace(data=Path(self.tmp.name)), models=stream_models, identify=identify,
                                 run=run, seen=lambda *a, **k: None, dictations=Dictations(), platform=self.history)
        runner = await openai_api.start(server, "127.0.0.1", 0)
        self.addAsyncCleanup(runner.cleanup)
        self.url = f"http://127.0.0.1:{runner.addresses[0][1]}/v1/stream"
        self.http = aiohttp.ClientSession()
        self.addAsyncCleanup(self.http.close)

    async def held(self) -> None:
        """Until the call named in `self.holding` is running on the worker thread."""
        self.assertTrue(await asyncio.get_running_loop().run_in_executor(None, self.entered.wait, 10), f"no {self.holding} call started")

    async def let_go(self) -> None:
        """Lets the held call go on and waits until the worker thread has nothing left to do."""
        await asyncio.sleep(0.2)  # the handler has seen the end and left
        self.release.set()
        await asyncio.get_running_loop().run_in_executor(self.executor, lambda: None)
        await asyncio.sleep(0.05)

    async def end(self, ws, how: str) -> None:
        if how == "cancel":
            await ws.send_json({"type": "cancel"})
        elif how == "error":
            await ws.send_str("not json")
        await ws.close()

    # MARK: A stream that ends drops its pause work

    async def test_an_ended_stream_stops_decoding_chunks(self):
        for how in ("cancel", "leave", "error"):
            with self.subTest(how):
                self.entered.clear(), self.release.clear()
                real = StreamModels(self.processor)
                answer = real.cohere.cohere_graph.generate

                def generate(*args, **kwargs):
                    out = answer(*args, **kwargs)
                    self.hold("chunk")
                    return out

                real.cohere.cohere_graph.generate = generate
                await self.serve(real)
                self.holding = "chunk"
                audio = np.concatenate([talk(100), quiet(0.5)])  # three or four 35 s chunks
                async with self.http.ws_connect(self.url, headers={"Authorization": "a"}) as ws:
                    await ws.receive_json()
                    await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en"})
                    await ws.send_bytes(audio.tobytes())
                    await self.held()
                    await self.end(ws, how)
                await self.let_go()
                self.assertEqual(len(real.cohere.cohere_graph.calls), 1, "chunks were decoded for a stream that had ended")
                self.assertEqual((real.qwen.calls, self.errors), ([], []))
                # What the call had finished is kept: a session whose pass was cancelled.
                self.assertEqual(len(real.sessions[0].complete), 1)

    async def test_an_ended_stream_stops_cleaning_sentences(self):
        for how in ("cancel", "leave", "error"):
            with self.subTest(how):
                self.entered.clear(), self.release.clear()
                await self.serve(TextModels(self.hold))
                self.holding = "sentence"
                async with self.http.ws_connect(self.url, headers={"Authorization": "a"}) as ws:
                    await ws.receive_json()
                    await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en", "layout": True})
                    await ws.send_bytes(np.concatenate([talk(4), quiet(0.5)]).tobytes())
                    await self.held()
                    await self.end(ws, how)
                await self.let_go()
                self.assertEqual(len(self.models.sentences()), 1, "sentences were cleaned for a stream that had ended")
                self.assertEqual((self.models.windows(), self.errors), ([], []))

    async def test_an_ended_stream_stops_laying_out(self):
        for how in ("cancel", "leave", "error"):
            with self.subTest(how):
                self.entered.clear(), self.release.clear()
                await self.serve(TextModels(self.hold))
                self.holding = "window"
                async with self.http.ws_connect(self.url, headers={"Authorization": "a"}) as ws:
                    await ws.receive_json()
                    await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en", "layout": True})
                    await ws.send_bytes(np.concatenate([talk(4), quiet(0.5)]).tobytes())
                    await self.held()
                    await self.end(ws, how)
                await self.let_go()
                self.assertEqual(len(self.models.sentences()), len(SENTENCES))
                self.assertEqual(len(self.models.windows()), 1, "windows were laid out for a stream that had ended")
                self.assertEqual(self.errors, [])

    def chunked(self):
        """The real Cohere path whose first decoded chunk is held on the worker thread."""
        real = StreamModels(self.processor)
        answer = real.cohere.cohere_graph.generate

        def generate(*args, **kwargs):
            out = answer(*args, **kwargs)
            self.hold("chunk")
            return out

        real.cohere.cohere_graph.generate = generate
        self.holding = "chunk"
        return real

    async def leave(self, ws, how: str) -> None:
        if how == "abort":
            ws._response.connection.transport.abort()  # the connection is lost: no close frame
        await ws.close()

    async def test_a_cancel_or_error_drops_the_work_before_the_close_is_answered(self):
        # The app sends its cancel (or a message the server answers with an error) and then
        # neither reads nor closes: the server's close waits for the app's close frame. The
        # stream's model call must end at its next chunk now, not when that wait is over.
        for how in ("cancel", "error"):
            with self.subTest(how):
                self.entered.clear(), self.release.clear()
                real = self.chunked()
                await self.serve(real)
                audio = np.concatenate([talk(100), quiet(0.5)])
                ws = await self.http.ws_connect(self.url, headers={"Authorization": "a"}, autoclose=False)
                try:
                    await ws.receive_json()
                    await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en"})
                    await ws.send_bytes(audio.tobytes())
                    await self.held()
                    await (ws.send_json({"type": "cancel"}) if how == "cancel" else ws.send_str("not json"))
                    await self.let_go()
                    self.assertFalse(ws.closed)  # the close frame is still unanswered
                    self.assertEqual(len(real.cohere.cohere_graph.calls), 1, "chunks were decoded while the close was awaited")
                    self.assertEqual((real.qwen.calls, self.errors), ([], []))
                finally:
                    await ws.close()

    async def test_the_app_leaving_during_the_stop_drops_the_pause_work(self):
        # The stop waits for a pause pass over the same audio (its own work). The app leaves
        # meanwhile, with a close frame or without one: the pass ends at its next chunk.
        for how in ("close", "abort"):
            with self.subTest(how):
                self.entered.clear(), self.release.clear()
                real = self.chunked()
                await self.serve(real)
                audio = np.concatenate([talk(100), quiet(0.5)])
                ws = await self.http.ws_connect(self.url, headers={"Authorization": "a"})
                await ws.receive_json()
                await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en"})
                await ws.send_bytes(audio.tobytes())
                await self.held()
                await ws.send_json({"type": "stop", "samples": audio.size})
                await asyncio.sleep(0.1)
                await self.leave(ws, how)
                await self.let_go()
                self.assertEqual(len(real.cohere.cohere_graph.calls), 1, "chunks were decoded after the app had left")
                self.assertEqual((real.passes, real.qwen.calls, self.errors), ([(audio.size, "en")], [], []))
                self.assertEqual(self.history.rows, [])

    async def test_the_app_leaving_during_the_stop_starts_no_new_pass(self):
        # The stop brings more audio, so the pause pass in flight is obsolete and a pass over
        # the final audio would follow. The app leaves first: no such pass is started.
        for how in ("close", "abort"):
            with self.subTest(how):
                self.entered.clear(), self.release.clear()
                await self.serve(TextModels(self.hold))
                self.holding = "recognition"
                audio, more = np.concatenate([talk(4), quiet(0.5)]), talk(2, seed=5)
                ws = await self.http.ws_connect(self.url, headers={"Authorization": "a"})
                await ws.receive_json()
                await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en", "layout": True})
                await ws.send_bytes(audio.tobytes())
                await self.held()
                await ws.send_bytes(more.tobytes())
                await ws.send_json({"type": "stop", "samples": audio.size + more.size})
                await asyncio.sleep(0.1)
                await self.leave(ws, how)
                await self.let_go()
                self.assertEqual(self.models.passes, [(audio.size, "en")], "a recognition pass was started after the app had left")
                self.assertEqual((self.models.qwen.calls, self.errors, self.history.rows), ([], [], []))

    async def test_the_app_leaving_during_the_stops_own_pass_ends_it(self):
        # No pause, so the stop's pass over the whole recording is the first. The app leaves
        # while its first chunk is decoded: the other chunks are not.
        for how in ("close", "abort"):
            with self.subTest(how):
                self.entered.clear(), self.release.clear()
                real = self.chunked()
                await self.serve(real)
                audio = talk(100)
                ws = await self.http.ws_connect(self.url, headers={"Authorization": "a"})
                await ws.receive_json()
                await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en"})
                await ws.send_bytes(audio.tobytes())
                await ws.send_json({"type": "stop", "samples": audio.size})
                await self.held()
                await self.leave(ws, how)
                await self.let_go()
                self.assertEqual(len(real.cohere.cohere_graph.calls), 1, "chunks were decoded after the app had left")
                self.assertEqual((real.qwen.calls, self.errors, self.history.rows), ([], [], []))

    async def test_the_app_leaving_during_the_last_layout_window_gets_no_result(self):
        # The stop's own pass, in its last model call: nothing after it can end the pass, so the
        # pass itself must see that the app left. No result is sent, no transcript is saved.
        for how in ("close", "abort", "cancel"):
            with self.subTest(how):
                self.entered.clear(), self.release.clear()
                await self.serve(TextModels(self.hold))
                self.holding = "window 3"  # of three
                audio = talk(4)
                messages = []
                ws = await self.http.ws_connect(self.url, headers={"Authorization": "a"})
                await ws.receive_json()
                await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en", "layout": True})
                await ws.send_bytes(audio.tobytes())
                await ws.send_json({"type": "stop", "samples": audio.size})
                await self.held()
                if how == "cancel":
                    await ws.send_json({"type": "cancel"})
                    await self.let_go()
                    while True:
                        message = await ws.receive(timeout=10)
                        if message.type != aiohttp.WSMsgType.TEXT:
                            break
                        messages.append(message.json())
                    await ws.close()
                else:
                    await self.leave(ws, how)
                    await self.let_go()
                await asyncio.sleep(0.1)
                self.assertEqual(len(self.models.windows()), 3)  # the call in flight finished
                self.assertEqual(self.history.rows, [], "a transcript was saved for a stream that had ended")
                self.assertEqual(([m["type"] for m in messages], self.errors), ([], []))

    async def test_a_live_stream_that_ends_stops_decoding_chunks(self):
        # Live phrases and a live stream's whole recording have no pause work to use again, but
        # Cohere still asks before each chunk whether the stream is over.
        for when in ("phrase", "stop"):
            for how in ("close", "abort", "cancel"):
                with self.subTest(when=when, how=how):
                    self.entered.clear(), self.release.clear()
                    real = self.chunked()
                    await self.serve(real)
                    # A phrase of three or four chunks that pauses; or no pause, and the stop's pass.
                    audio = np.concatenate([talk(100), quiet(0.5)]) if when == "phrase" else talk(100)
                    ws = await self.http.ws_connect(self.url, headers={"Authorization": "a"})
                    await ws.receive_json()
                    await ws.send_json({"type": "start", "pause": .2, "language": "en"})
                    await ws.send_bytes(audio.tobytes())
                    if when == "stop":
                        await ws.send_json({"type": "stop", "samples": audio.size})
                    await self.held()
                    if how == "cancel":
                        await ws.send_json({"type": "cancel"})
                        await self.let_go()
                        await ws.close()
                    else:
                        await self.leave(ws, how)
                        await self.let_go()
                    self.assertEqual(len(real.cohere.cohere_graph.calls), 1, "chunks were decoded for a live stream that had ended")
                    self.assertEqual((real.qwen.calls, self.errors, self.history.rows), ([], [], []))

    async def test_a_stream_that_goes_on_is_not_cancelled(self):
        # The same held call, and then the stop: every chunk, sentence and window is done.
        await self.serve(TextModels(self.hold))
        self.holding = "sentence"
        audio = np.concatenate([talk(4), quiet(0.5)])
        async with self.http.ws_connect(self.url, headers={"Authorization": "a"}) as ws:
            await ws.receive_json()
            await ws.send_json({"type": "start", "live": False, "pause": .2, "language": "en", "layout": True})
            await ws.send_bytes(audio.tobytes())
            await self.held()
            await ws.send_json({"type": "stop", "samples": audio.size})
            await asyncio.sleep(0.1)
            self.release.set()
            result = await ws.receive_json(timeout=10)
        self.assertEqual(result["type"], "result")
        self.assertEqual((len(self.models.sentences()), len(self.models.windows())), (len(SENTENCES), 3))
        self.assertEqual(len(self.models.passes), 1)
        self.assertAlmostEqual(result["seconds"], 3 * CALL_SECONDS)  # Cohere, the cleanup, the layout

    # MARK: A stop while the first live phrase is still being transcribed

    async def live_stop(self, start: dict, more: np.ndarray | None = None):
        """Automatic language, live phrases. The first phrase's transcription is held until the
        stop has arrived. Returns the messages after `ready`."""
        await self.serve(TextModels(self.hold, "Stuur het bestand nu."))
        self.holding = "recognition"
        audio = np.concatenate([talk(3.2), quiet(0.5)])
        sent = audio if more is None else np.concatenate([audio, more])
        messages = []
        async with self.http.ws_connect(self.url, headers={"Authorization": "a"}) as ws:
            await ws.receive_json()
            await ws.send_json({"type": "start", "pause": .2, **start})
            await ws.send_bytes(audio.tobytes())
            await self.held()  # the phrase is in Cohere; its language is not known yet
            if more is not None:
                await ws.send_bytes(more.tobytes())
            await ws.send_json({"type": "stop", "samples": sent.size})
            await asyncio.sleep(0.1)
            self.release.set()
            while not messages or messages[-1]["type"] not in ("result", "error"):
                messages.append(await ws.receive_json(timeout=10))
        return messages, sent

    async def test_live_stop_during_the_first_phrase_with_cleanup(self):
        messages, sent = await self.live_stop({})
        self.assertEqual([m["type"] for m in messages], ["partial", "tail", "result"], messages)
        partial, tail, result = messages
        self.assertEqual((partial["language"], tail["language"], result["language"]), ("nl", "nl", "nl"))
        self.assertEqual((tail["tail"], result["tail"], result["partials"]), ("", "", 1))
        self.assertEqual(result["text"], "Stuur het bestand nu.")
        # The phrase's Automatic pass, then the whole recording in the language it found.
        self.assertEqual(self.models.passes, [(self.models.passes[0][0], None), (sent.size, "nl")])
        self.assertEqual(self.errors, [])
        for _ in range(100):
            if self.history.rows:
                break
            await asyncio.sleep(0.01)
        self.assertEqual((self.history.rows[-1].language, self.history.rows[-1].text), ("nl", result["text"]))

    async def test_live_stop_during_the_first_phrase_without_cleanup(self):
        messages, sent = await self.live_stop({"cleanup": False})
        self.assertEqual([m["type"] for m in messages], ["partial", "tail", "result"], messages)
        self.assertEqual([m["language"] for m in messages], ["nl", "nl", "nl"])
        self.assertEqual(self.models.qwen.calls, [])
        self.assertEqual(self.models.passes[-1], (sent.size, "nl"))

    async def test_live_stop_during_the_first_phrase_with_more_speech(self):
        more = talk(2, seed=5)
        messages, sent = await self.live_stop({}, more)
        self.assertEqual([m["type"] for m in messages], ["partial", "tail", "result"], messages)
        self.assertEqual([m["language"] for m in messages], ["nl", "nl", "nl"])
        self.assertEqual(messages[1]["tail"], "Stuur het bestand nu.")
        # The tail and the whole recording are decoded in the phrase's language, not detected again.
        self.assertEqual([language for _, language in self.models.passes], [None, "nl", "nl"])
        self.assertEqual(self.models.passes[-1][0], sent.size)

    async def test_the_stops_own_language_still_wins(self):
        await self.serve(TextModels(self.hold, "Stuur het bestand nu."))
        self.holding = "recognition"
        audio = np.concatenate([talk(3.2), quiet(0.5)])
        more = talk(2, seed=5)
        async with self.http.ws_connect(self.url, headers={"Authorization": "a"}) as ws:
            await ws.receive_json()
            await ws.send_json({"type": "start", "pause": .2})
            await ws.send_bytes(audio.tobytes())
            await self.held()
            await ws.send_bytes(more.tobytes())
            await ws.send_json({"type": "stop", "samples": audio.size + more.size, "language": "de"})
            await asyncio.sleep(0.1)
            self.release.set()
            messages = []
            while not messages or messages[-1]["type"] not in ("result", "error"):
                messages.append(await ws.receive_json(timeout=10))
        self.assertEqual([m["type"] for m in messages], ["partial", "tail", "result"], messages)
        self.assertEqual([m["language"] for m in messages], ["nl", "de", "de"])
        self.assertEqual([language for _, language in self.models.passes], [None, "de", "de"])


class Caches(unittest.TestCase):
    """The cleanup's and the layout's work that a later pass may use, and their cancellation."""

    def test_layout_calls_are_remembered_by_their_exact_input(self):
        text = " ".join(f"This is sentence number {i} of the note." for i in range(1, 10))
        models_ = LayoutModels()
        plain = layout.lay(models_, text, "en")
        self.assertEqual(len(models_.qwen.calls), 3)
        cache: layout.LayoutCache = {}
        models_ = LayoutModels()
        self.assertEqual(layout.lay(models_, text, "en", cache=cache), plain)
        self.assertEqual((len(models_.qwen.calls), len(cache)), (3, 3))
        self.assertEqual(layout.lay(models_, text, "en", cache=cache), plain)
        self.assertEqual(len(models_.qwen.calls), 3)  # nothing asked again
        # The text grew: only the windows after the old ones reach the model.
        longer = text + " And this is one more sentence at the end. It closes the note."
        self.assertEqual(layout.lay(models_, longer, "en", cache=cache), layout.lay(LayoutModels(), longer, "en"))
        self.assertEqual((len(models_.qwen.calls), len(cache)), (4, 4))
        # Another text for a window is another input: that window and those after it are asked again
        # (each call carries the text laid out before it).
        other = longer.replace("number 5", "number five")
        self.assertEqual(layout.lay(models_, other, "en", cache=cache), layout.lay(LayoutModels(), other, "en"))
        self.assertEqual((len(models_.qwen.calls), len(cache)), (7, 4))
        # Another style has another prompt: nothing matches, and the old entries go.
        keys = set(cache)
        calls = len(models_.qwen.calls)
        self.assertEqual(layout.lay(models_, text, "en", style="note", cache=cache), layout.lay(LayoutModels(), text, "en", style="note"))
        self.assertGreater(len(models_.qwen.calls), calls)
        self.assertFalse(keys & set(cache))
        # Text already typed before it (`before`) is part of the input too.
        calls = len(models_.qwen.calls)
        layout.lay(models_, text, "en", "Typed before.", cache=cache)
        self.assertEqual(len(models_.qwen.calls), calls + 3)

    def test_layout_and_cleanup_stop_between_model_calls(self):
        text = " ".join(f"This is sentence number {i} of the note." for i in range(1, 10))
        models_ = LayoutModels()
        cache: layout.LayoutCache = {}
        left = {"calls": 2}

        def cancelled():
            left["calls"] -= 1
            return left["calls"] < 0

        with self.assertRaises(Cancelled):
            layout.lay(models_, text, "en", cache=cache, cancelled=cancelled)
        self.assertEqual((len(models_.qwen.calls), len(cache)), (2, 2))
        self.assertEqual(layout.lay(models_, text, "en", cache=cache), layout.lay(LayoutModels(), text, "en"))
        self.assertEqual(len(models_.qwen.calls), 3)  # the two it finished were kept

        settings = cleanup.Settings([])
        sentences: cleanup.SentenceCache = {}
        models_ = CleanupModels()
        left["calls"] = 1
        with self.assertRaises(Cancelled):
            cleanup.clean(models_, "Send the first file. Then send the second one. And the third.", "en", settings, "", sentences, cancelled)
        self.assertEqual((len(models_.qwen.calls), len(sentences)), (1, 1))
        full = cleanup.clean(models_, "Send the first file. Then send the second one. And the third.", "en", settings, "", sentences)
        self.assertEqual(full, cleanup.clean(CleanupModels(), "Send the first file. Then send the second one. And the third.", "en", settings))
        self.assertEqual(len(models_.qwen.calls), 3)


if __name__ == "__main__":
    unittest.main(verbosity=2)
