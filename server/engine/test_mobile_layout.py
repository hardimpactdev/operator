"""The mobile layout pass: the word guard, the reply parser, the state, the prompt's parity with the
Mac, and the routes (layout on request only), without a GPU."""
import asyncio
import io
import json
import re
import tempfile
import unittest
import wave
from pathlib import Path
from types import SimpleNamespace

import aiohttp
import numpy as np

from operator_server import mobile_layout as layout, openai_api
import layout_eval
from operator_server.platform import DeviceClient
from operator_server.server import Dictations
from test_mobile_cleanup import Models as CleanupModels


class Models(CleanupModels):
    """The cleanup test's fake decider, answering layout prompts: `reply` when set, else the
    open block and the new sentences copied (the prompt's Open and New lines)."""

    def __init__(self):
        super().__init__()
        qwen = self.qwen

        def rewrite(digest, ids, limit, stop, drafts, width=None):
            qwen.calls.append((qwen.tokenizer.decode(qwen.prefix), qwen.tokenizer.decode(ids)))
            qwen.last_ids = ids
            if qwen.reply is not None:
                return qwen.tokenizer.encode(qwen.reply)
            user = qwen.tokenizer.decode(ids).split("<|im_end|>", 1)[0]
            if "Open:\n" not in user:  # a cleanup prompt: echo its text, as the cleanup fake does
                return qwen.tokenizer.encode(user.split("Text: ", 1)[1])
            open_block = user.split("Open:\n", 1)[1].split("New: ", 1)[0].strip()
            new = user.split("New: ", 1)[1]
            return qwen.tokenizer.encode((open_block + " " + new).strip())

        qwen.rewrite = rewrite


LIST = "So, I want three apples, four bananas and three oranges."
LAID = "So, I want:\n- three apples\n- four bananas\n- three oranges"


class Rules(unittest.TestCase):
    def test_words(self):
        self.assertEqual(layout.words("Pay 1.5 for a re-sign; (it’s) devbox.local, Café!\n- x"),
                         ["pay", "1.5", "for", "a", "re-sign", "it's", "devbox.local", "cafe", "x"])
        self.assertFalse(layout.same_words("Pay 1.5 now.", "Pay 15 now."), "a number keeps its point")
        self.assertFalse(layout.same_words("Please re-sign it.", "Please resign it."), "a hyphen is part of the word")
        self.assertTrue(layout.same_words("Café, said “Nick”.", "Cafe said 'Nick'"), "case, diacritics and quotes are not words")

    def test_same_words(self):
        self.assertTrue(layout.same_words(LIST, LAID, "en"), "a list keeps the words")
        self.assertFalse(layout.same_words(LIST, "So, I want:\n- three apples\n- four bananas", "en"), "a dropped item")
        self.assertFalse(layout.same_words("Here's my list:", "Here's my list:\n- Operator"), "an invented item")
        self.assertFalse(layout.same_words("We went home.", "We drove home."), "a changed word")
        self.assertFalse(layout.same_words("milk eggs", "eggs milk"), "a changed order")
        # A conjunction may go right before a list's last item, in the dictation's language only.
        self.assertTrue(layout.same_words("We moeten A, B en C doen.", "We moeten:\n- A\n- B\n- C doen.", "nl"), "Dutch 'en' may go")
        self.assertFalse(layout.same_words("We moeten A, B en C doen.", "We moeten:\n- A\n- B\n- C doen.", "en"), "not in English")
        self.assertTrue(layout.same_words("Kies: melk of suiker.", "Kies:\n- melk\n- suiker.", "nl-NL"), "Dutch 'of'")
        self.assertFalse(layout.same_words("Kies: melk of suiker.", "Kies:\n- melk\n- suiker.", "en"), "English has no 'of' conjunction")
        self.assertFalse(layout.same_words("A cup of tea:\n- milk", "A cup tea:\n- milk", "nl"), "a conjunction stays where no item starts")
        self.assertFalse(layout.same_words("We want milk and eggs.", "We want milk eggs.", "en"), "a conjunction stays outside a list")
        self.assertFalse(layout.same_words("A:\n- milk and eggs\n- bread", "A:\n- milk eggs\n- bread", "en"), "and inside an item that is not the last")
        self.assertTrue(layout.same_words("A: milk and eggs or bread.", "A:\n- milk and eggs\n- bread.", "en"), "only the one before the last item")
        self.assertTrue(layout.same_words("Kies: melk of suiker.", "Kies:\n- melk\n- suiker."), "unknown language: every language's conjunctions")
        self.assertEqual(layout.last_item_starts("A:\n- b c\n- d\n\nE:\n- f"), {3, 5})

    def test_parse_join_last_words(self):
        self.assertEqual(layout.parse("\nOn another note."), (True, "On another note."))
        self.assertEqual(layout.parse("Open:\nA:\n- b\n\n\n\nC.\n"), (False, "A:\n- b\n\nC."))
        self.assertIsNone(layout.parse(" \n "))
        self.assertEqual(layout.parse("A:\n- b\nC.")[1], "A:\n- b\n\nC.", "text after a list starts a paragraph")
        self.assertEqual(layout.parse("A:\n- b\n\n- c")[1], "A:\n- b\n- c", "no break between two items")
        self.assertEqual(layout.parse("<think>\n\n</think>\n\nA.")[1], "A.")
        self.assertEqual(layout.join("A.", True, "B."), "A.\n\nB.")
        self.assertEqual(layout.join("A:\n- b", False, "- c"), "A:\n- b\n- c")
        self.assertEqual(layout.join("A b.", False, "C."), "A b. C.")
        self.assertEqual(layout.last_words("one two\n\n- three\n- four", 3), "two\n\n- three\n- four")
        self.assertEqual(layout.part("", "", "Hi."), "Open:\nNew: Hi.")
        self.assertEqual(layout.part("Old.", "A:\n- b", "C."), "Done: Old.\nOpen:\nA:\n- b\nNew: C.")

    def test_state(self):
        state = layout.State()
        state.apply("I'll give you a list.", "I'll give you a list.")
        state.apply("I'll give you a list. I want:\n- two pears\n- a melon", "I want two pears and a melon.")
        self.assertEqual(state.open, "I'll give you a list. I want:\n- two pears\n- a melon")
        state.apply("I'll give you a list. I want:\n- two pears\n- a melon\n\nThat's it.", "That's it.")
        self.assertEqual(state.frozen, "I'll give you a list. I want:\n- two pears\n- a melon")
        self.assertEqual(state.open, "That's it.")
        state.apply("That's it. Bye and Operator.", "Bye.")
        self.assertEqual(state.rejected, 1)
        self.assertEqual(state.text, "I'll give you a list. I want:\n- two pears\n- a melon\n\nThat's it. Bye.")
        state.apply(None, "Done.")
        self.assertEqual(state.rejected, 1, "no reply is no rejection")
        self.assertEqual(state.open, "That's it. Bye. Done.")
        after = layout.State(frozen="A.", frozen_ends_paragraph=False)
        after.apply("\nB.", "B.")
        self.assertEqual(after.text, "A.\n\nB.")
        long = " ".join(f"w{i}" for i in range(1, 161))
        prose = layout.State()
        prose.apply(long, long)
        self.assertEqual(prose.open, "")
        self.assertFalse(prose.frozen_ends_paragraph)
        items = layout.State()
        lines = "Intro:\n- " + long + "\n- a\n- b"
        items.apply(lines, lines.replace("\n- ", " ").replace("\n", " "))
        self.assertEqual(items.open, "- a\n- b")
        self.assertEqual(items.text, lines)

    def test_lay_with_the_model(self):
        model = Models()
        intro = "So let's see how this works. I'll give you a short shopping list."
        model.qwen.reply = intro + " " + LAID
        text = intro + " " + LIST
        self.assertEqual(layout.lay(Models(), text, "nl"), text, "the English 'and' may not go in a Dutch dictation")
        laid = layout.lay(model, text, "en")
        self.assertEqual(laid, intro + " " + LAID, "the reply is used when it keeps the words")
        self.assertIn("system\n" + layout.PROMPT["system"][:40], model.qwen.calls[0][0])
        self.assertIn("Open:\nNew: So let's see", model.qwen.calls[0][1])
        model = Models()
        model.qwen.reply = intro + " So, I want:\n- three apples\n- four pears"
        self.assertEqual(layout.lay(model, text, "en"), text, "a changed word keeps the sentences as they are")
        model = Models()
        self.assertEqual(layout.lay(model, "Short note.", "en"), "Short note.")
        self.assertFalse(model.qwen.calls, "too short for a call")
        model = Models()
        model.qwen.reply = "Before that we said hello. Now the list:\n- one\n- two\n- three"
        tail = layout.lay(model, "Now the list: one, two and three. That is all for today, thanks.", "en", before="Before that we said hello.")
        self.assertTrue(tail.startswith("Now the list"), tail)
        self.assertNotIn("Before that", tail, "the typed text is context, not output")

    def test_prompt_matches_mac(self):
        root = Path(__file__).resolve().parents[2]
        source = root / "mac/whisper/Sources/OperatorWhisper/Text/Layout.swift"
        if not source.exists():
            self.skipTest("Mac source not in fixture; run repository conformance before packaging")
        swift = source.read_text()
        system = re.search(r'static let system = """\n(.*?)\n        """', swift, re.S)[1]
        self.assertEqual(layout.PROMPT["system"], "\n".join(x.removeprefix("        ") for x in system.splitlines()))
        strings = re.findall(r'"(?:[^"\\]|\\.)*"', re.search(r"static let examples: \[\(String, String\)\] = \[\n(.*?)\n    \]", swift, re.S)[1])
        self.assertEqual([json.loads(s) for s in strings], [t for pair in layout.PROMPT["examples"] for t in pair])
        for user, assistant in layout.PROMPT["examples"]:
            parts = user.split("Open:\n")[-1].split("New: ")
            self.assertTrue(layout.same_words(parts[0].replace("\n", " ") + " " + parts[1], assistant), assistant[:30])


class NoteStyle(unittest.TestCase):
    """The note style's prompt and the evaluation set, without a model."""

    def test_note_examples_keep_their_words(self):
        for user, assistant in layout.PROMPTS["note"]["examples"]:
            parts = user.split("Open:\n")[-1].split("New: ")
            self.assertTrue(layout.same_words(parts[0].replace("\n", " ") + " " + parts[1], assistant), assistant[:30])

    def test_evaluation_set_passes_the_guard(self):
        cases = layout_eval.CASES
        self.assertGreaterEqual(len(cases), 30)
        self.assertGreaterEqual(sum(c["kind"] == "plain" for c in cases), 10)
        self.assertEqual({c["language"] for c in cases}, {"en", "nl"})
        for case in cases:
            with self.subTest(case["id"]):
                self.assertTrue(layout.same_words(case["text"], case["expected"], case["language"]), "the expected layout keeps the words")
                listed = layout_eval.items(case["expected"])
                if case["kind"] == "list":
                    self.assertGreaterEqual(len(listed), 3)
                else:
                    self.assertFalse(listed, "a plain note gets no list")

    def test_scoring(self):
        self.assertEqual(layout_eval.normal("A:\n- b,\n- and c.\n\n\nD."), ["A:", "- b", "- c", "", "D"])
        self.assertEqual(layout_eval.items("A:\n- b\n- or c"), ["- b", "- c"])

    def test_lay_uses_the_style_prompt(self):
        text = "So, I want to list a couple of benefits, it's fast, it's good, and it's very reliable."
        model = Models()
        model.qwen.reply = "So, I want to list a couple of benefits:\n- it's fast\n- it's good\n- it's very reliable."
        self.assertEqual(layout.lay(model, text, "en", style="note"), model.qwen.reply)
        self.assertIn(layout.PROMPTS["note"]["system"][:40], model.qwen.calls[0][0])
        model = Models()
        model.qwen.reply = None
        layout.lay(model, text, "en")
        self.assertIn(layout.PROMPT["system"][:40], model.qwen.calls[0][0], "message is the default")
        with self.assertRaises(KeyError):
            layout.lay(Models(), text, "en", style="poem")

    def test_note_open_block_freezes_sooner(self):
        long = " ".join(f"w{i}" for i in range(1, 101))
        note = layout.State(max_open=layout.MAX_OPEN["note"])
        note.apply(long, long)
        self.assertEqual(note.open, "")
        message = layout.State()
        message.apply(long, long)
        self.assertEqual(message.open, long)


class Routes(unittest.IsolatedAsyncioTestCase):
    async def test_layout_on_request_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            models = Models()
            models.transcribe_auto = lambda audio, language: ("So let's see how this works. I'll give you a short shopping list. " + LIST, language or "en")
            models.qwen.reply = None
            laid = {"text": None, "same": False}

            async def identify(token):
                return DeviceClient(1, "Phone", 11, "A", "Team") if token == "a" else None

            async def run(fn, *args):
                if fn is layout.lay:
                    laid["text"], laid["before"], laid["style"] = args[1], args[3], args[4]
                    return (args[1] if laid["same"] else "LAID OUT"), .01
                return fn(*args), .01

            server = SimpleNamespace(clients=SimpleNamespace(data=Path(tmp)), models=models, identify=identify,
                                     run=run, seen=lambda *a, **k: None, dictations=Dictations(), platform=None)
            runner = await openai_api.start(server, "127.0.0.1", 0)
            base = f"http://127.0.0.1:{runner.addresses[0][1]}"
            samples = (np.sin(np.arange(16000) * .1) * 8000).astype("<i2")
            async with aiohttp.ClientSession() as http:
                async def stream(start_extra):
                    async with http.ws_connect(base + "/v1/stream", headers={"Authorization": "a"}) as ws:
                        await ws.receive_json()
                        await ws.send_json({"type": "start", "language": "en", "pause": .2, **start_extra})
                        await ws.send_bytes(samples.tobytes())
                        await ws.send_json({"type": "stop", "samples": samples.size})
                        return await ws.receive_json(timeout=3)
                plain = await stream({})
                self.assertEqual(plain["type"], "result")
                self.assertFalse(plain["layout"])
                self.assertFalse(plain["layoutRequested"])
                self.assertNotEqual(plain["text"], "LAID OUT")
                result = await stream({"layout": True})
                self.assertTrue(result["layout"])
                self.assertTrue(result["layoutRequested"])
                self.assertEqual(laid["style"], "message", "message is the default style")
                await stream({"layout": True, "style": "note"})
                self.assertEqual(laid["style"], "note")
                # A layout that leaves the text as it was says so: requested, not laid out.
                laid["same"] = True
                unchanged = await stream({"layout": True, "style": "note"})
                self.assertFalse(unchanged["layout"])
                self.assertTrue(unchanged["layoutRequested"])
                laid["same"] = False
                async with http.ws_connect(base + "/v1/stream", headers={"Authorization": "a"}) as ws:
                    await ws.receive_json()
                    await ws.send_json({"type": "start", "layout": True, "style": "poem"})
                    self.assertEqual((await ws.receive_json())["code"], "bad-request")
                self.assertEqual(result["text"], "LAID OUT")
                self.assertEqual(result["tail"], "LAID OUT", "no phrase was streamed: the tail is the text")
                self.assertIn("shopping list", laid["text"])
                # `live: false` (Stream text off, and notes): no phrase and no tail; the result is
                # the whole recording laid out as one text. A live client gets the tail first.
                speech = (np.sin(np.arange(8000) / 16000 * 440 * 2 * np.pi) * 8000).astype("<i2")
                # 0.3 s syllables with 0.1 s gaps, so the speech gate hears a voice, not a hum.
                syllable = np.concatenate([speech[:4800], np.zeros(1600, dtype="<i2")])
                sentence = np.tile(syllable, 12)
                pause = np.zeros(19200, dtype="<i2")

                async def dictate(start_extra):
                    async with http.ws_connect(base + "/v1/stream", headers={"Authorization": "a"}) as ws:
                        await ws.receive_json()
                        await ws.send_json({"type": "start", "language": "en", **start_extra})
                        await ws.send_bytes(sentence.tobytes())
                        await ws.send_bytes(pause.tobytes())
                        await asyncio.sleep(0.3)
                        await ws.send_bytes(speech.tobytes())
                        laid["text"] = None
                        await ws.send_json({"type": "stop", "samples": sentence.size + pause.size + speech.size})
                        messages = []
                        while not messages or messages[-1]["type"] != "result":
                            messages.append(await ws.receive_json(timeout=3))
                        return messages
                messages = await dictate({"live": False, "layout": True})
                self.assertEqual([m["type"] for m in messages], ["result"], "no phrase and no tail")
                self.assertEqual(messages[-1]["text"], "LAID OUT")
                self.assertTrue(messages[-1]["layout"])
                messages = await dictate({"live": False})
                self.assertEqual([m["type"] for m in messages], ["result"])
                self.assertFalse(messages[-1]["layoutRequested"])
                messages = await dictate({"layout": True})
                self.assertEqual([m["type"] for m in messages], ["partial", "tail", "result"])
                self.assertNotIn("text", messages[1], "a live client gets the tail alone")
                self.assertEqual(messages[1]["tail"], "LAID OUT")
                async with http.ws_connect(base + "/v1/stream", headers={"Authorization": "a"}) as ws:
                    await ws.receive_json()
                    await ws.send_json({"type": "start", "layout": "maybe"})
                    self.assertEqual((await ws.receive_json())["code"], "bad-request")
                wav = io.BytesIO()
                with wave.open(wav, "wb") as w:
                    w.setparams((1, 2, 16000, 0, "NONE", ""))
                    w.writeframes(samples.tobytes())
                # The upload recovery's layout of the text after the typed phrases.
                async with http.post(base + "/v1/layout", headers={"Authorization": "a"},
                                     json={"text": "I want apples, pears and plums.", "context": "Alpha phrase.", "language": "en"}) as response:
                    self.assertEqual(response.status, 200)
                    body = await response.json()
                    self.assertEqual(body["text"], "LAID OUT")
                    self.assertTrue(body["layout"])
                    self.assertTrue(body["layoutRequested"])
                    self.assertEqual(laid["before"], "Alpha phrase.")
                    self.assertEqual(laid["style"], "message")
                async with http.post(base + "/v1/layout", headers={"Authorization": "a"},
                                     json={"text": "I want apples, pears and plums.", "style": "note"}) as response:
                    self.assertEqual(response.status, 200)
                    self.assertEqual(laid["style"], "note")
                async with http.post(base + "/v1/layout", headers={"Authorization": "a"}, json={"text": "x", "style": "poem"}) as response:
                    self.assertEqual(response.status, 400)
                async with http.post(base + "/v1/layout", headers={"Authorization": "a"}, json={"text": 5}) as response:
                    self.assertEqual(response.status, 400)
                async with http.post(base + "/v1/layout", json={"text": "x"}) as response:
                    self.assertEqual(response.status, 401)
                for value, want in [(None, False), ("true", True), ("false", False)]:
                    form = aiohttp.FormData()
                    form.add_field("file", wav.getvalue(), filename="a.wav")
                    form.add_field("response_format", "verbose_json")
                    if value is not None:
                        form.add_field("layout", value)
                    async with http.post(base + "/v1/audio/transcriptions", headers={"Authorization": "a"}, data=form) as response:
                        self.assertEqual(response.status, 200)
                        body = await response.json()
                        self.assertEqual(body["layout"], want)
                        self.assertEqual(body["layoutRequested"], want)
                        self.assertEqual(body["text"] == "LAID OUT", want)
                form = aiohttp.FormData()
                form.add_field("file", wav.getvalue(), filename="a.wav")
                form.add_field("layout", "true")
                form.add_field("style", "note")
                async with http.post(base + "/v1/audio/transcriptions", headers={"Authorization": "a"}, data=form) as response:
                    self.assertEqual(response.status, 200)
                    self.assertEqual(laid["style"], "note")
            await runner.cleanup()


if __name__ == "__main__":
    unittest.main()
