"""Mobile cleanup rules and real HTTP/WebSocket ownership tests, without a GPU."""
import asyncio
import io
import json
import re
import tempfile
import unittest
import uuid
import wave
from pathlib import Path
from types import SimpleNamespace

import aiohttp
import numpy as np

from operator_server import mobile_cleanup as cleanup, openai_api, dictionary
from operator_server.platform import DeviceClient
from operator_server.server import Dictations


class Tokenizer:
    """Words and spaces as tokens. Like Qwen's backend, text never becomes a markup token."""

    def __init__(self):
        self.ids = {x: i for i, x in enumerate(['<|im_start|>', '<|im_end|>', '<think>', '</think>', '<|endoftext|>'] + [str(d) for d in range(10)])}
        self.text = {}
        tokenizer = self

        class Model:
            def tokenize(self, piece):
                if piece not in tokenizer.text:
                    tokenizer.text[piece] = 1000 + len(tokenizer.text)
                return [SimpleNamespace(id=tokenizer.text[piece])]

        class Split:
            def pre_tokenize_str(self, text):
                return [(t, None) for t in re.findall(r'\s+|[^\s]+', text)]

        self.backend_tokenizer = SimpleNamespace(normalizer=None, pre_tokenizer=Split(), model=Model())

    def convert_tokens_to_ids(self, text):
        return self.ids[text]

    def encode(self, text, add_special_tokens=False):
        """As AutoTokenizer: text that spells a markup token becomes it (mobile_layout splits at "<")."""
        return [self.ids[t] if t in self.ids else self.backend_tokenizer.model.tokenize(t)[0].id
                for t in re.findall(r'\s+|[^\s]+', text)]

    def decode(self, ids):
        reverse = {v: k for k, v in self.ids.items()} | {v: k for k, v in self.text.items()}
        return ''.join(reverse[i] for i in ids)


class Decider:
    def __init__(self):
        self.tokenizer = Tokenizer()
        self.calls = []
        self.reply = None

    def tokens(self):
        return {k: self.tokenizer.ids[k] for k in ['<|im_start|>', '<|im_end|>', '<think>', '</think>'] + [str(d) for d in range(10)]}

    def add_prefix(self, ids):
        self.prefix = ids
        return 'exact-prefix'

    def rewrite(self, digest, ids, limit, stop, drafts):
        self.calls.append((self.tokenizer.decode(self.prefix), self.tokenizer.decode(ids)))
        self.last_ids = ids
        text = self.tokenizer.decode(ids).split('Text: ', 1)[1].split('<|im_end|>', 1)[0]
        reply = self.reply if self.reply is not None else text
        return [self.tokenizer.backend_tokenizer.model.tokenize(t)[0].id for t in re.findall(r'\s+|[^\s]+', reply)]


class Models:
    def __init__(self):
        self.qwen = Decider()

    def decider(self, _):
        return self.qwen

    def transcribe_auto(self, audio, language):
        return 'Milu and Hauser have 3 terabytes and 5 kilometers.', language or 'en'


def polished(model, text, language, terms, before=''):
    settings = cleanup.Settings(terms, profanity=cleanup.PROFANITY)
    return cleanup.finish(cleanup.clean(model, text, language, settings, before), True, language, settings)


class Rules(unittest.TestCase):
    """The Mac's behavior (parity/: every case there is compared with the Swift code)."""

    def test_reuse_needs_the_same_sentence_context_language_and_dictionary(self):
        models = Models()
        settings = cleanup.Settings(['Incus'])
        cache = {}

        def run(text, lang='en', options=settings):
            return cleanup.clean(models, text, lang, options, cache=cache)

        first = 'Restart Incas.'
        self.assertTrue(settings.proposals(first))  # ordered options and notes in the rewrite
        full = first + ' Send the update.'
        self.assertEqual(run(first), run(first))
        self.assertEqual(len(models.qwen.calls), 1)
        result = run(full)
        self.assertEqual(len(models.qwen.calls), 2)  # only the new sentence
        self.assertEqual(result, cleanup.clean(Models(), full, 'en', settings))
        self.assertEqual(run(full), result)
        self.assertEqual(len(models.qwen.calls), 2)
        run('Cancel it. Send the update.')
        self.assertEqual(len(models.qwen.calls), 4)  # changed Before
        run('Cancel it. Send the update.', 'nl')
        self.assertEqual(len(models.qwen.calls), 6)
        run('Cancel it. Send the update.', 'nl', cleanup.Settings([]))
        self.assertEqual(len(models.qwen.calls), 8)
        self.assertEqual(len(cache), 2)  # only the latest pass

    def test_reference_and_default_replacements(self):
        model = Models()
        source = 'Milu and Hauser have 3 terabytes and 5 kilometers.'
        self.assertEqual(polished(model, source, 'en', ['Mealou', 'Hauzer']), 'Mealou and Hauzer have 3 TB and 5 km.')
        prefix, part = model.qwen.calls[0]
        self.assertIn('Reference: Mealou, Hauzer', prefix)
        self.assertIn('Unsure: "Mealou" (or "Milu"), "Hauzer" (or "Hauser")', part)
        # A refused rewrite keeps the default replacements and the filler rules' work, not the raw sentence.
        model.qwen.reply = 'Here is a poem about Mealou and the sea.'
        self.assertEqual(polished(model, 'um so Milu wrote it', 'en', ['Mealou']), 'So Mealou wrote it')
        model.qwen.reply = 'Your account works.'
        self.assertEqual(polished(model, 'My account works.', 'en', []), 'My account works.')
        model.qwen.reply = 'The service works.'
        self.assertEqual(polished(model, 'um the the service works', 'en', []), 'The service works.')

    def test_units_and_number_words(self):
        for source, expected in [('3 terabytes and 5 kilometers', '3 TB and 5 km'), ('3000 gigabytes', '3000 GB'),
                                 ('250 milliseconds, 2 megabits, 4 mebibytes', '250 ms, 2 Mbit, 4 MiB'),
                                 ('one hundred percent', '100%'), ('three terabytes', '3 TB'),
                                 ('one of the three terabytes', 'one of the 3 TB'), ('twenty-five kilometers', '25 km'),
                                 ('two point five kilometers', '2.5 km'), ('a hundred and five megabytes', '105 MB')]:
            self.assertEqual(cleanup.format_units(source), expected)
            self.assertEqual(cleanup.format_units(expected), expected)
        for text in ['one of them', 'three apples', '3 meters per second', '1/2 meters', 'folder/3 terabytes',
                     '3 terabytes.txt', '"3 terabytes"', '`3 terabytes`', '    3 terabytes', '3 bits']:
            self.assertEqual(cleanup.format_units(text), text)
        # Standalone cardinals and exact thousands (UnitSymbols.swift at 5ceb17f, the maintainer's Mac build).
        self.assertEqual(cleanup.format_units('200,000'), '200K')
        self.assertEqual(cleanup.format_units('twelve apples'), '12 apples')
        cases = json.loads((Path(__file__).parent / 'parity' / 'units-5ceb17f.json').read_text())
        self.assertEqual([[source, cleanup.format_units(source)] for source, _ in cases], cases)

    def test_versions_slashes_and_digit_runs(self):
        # Cohere recognitions from the maintainer's archive or their cleaned forms; same cases as UnitSymbolsTests.swift.
        for source, expected in [
                ('Is also looking to cut zero dot seven dot three, I think.', 'Is also looking to cut 0.7.3, I think.'),
                ('Is also looking to cut 0 dot 7 dot 3, I think.', 'Is also looking to cut 0.7.3, I think.'),
                ('When I say 0 dot 5 dot 6.', 'When I say 0.5.6.'),
                ('Upgrade to version two dot twelve dot one.', 'Upgrade to version 2.12.1.'),
                ('twenty-one dot three', '21.3'), ('one dot five gigabytes', '1.5 GB'), ('Already 0.5.6.', 'Already 0.5.6.'),
                ('So why is this wake slash sleeping feature missing?', 'So why is this wake/sleeping feature missing?'),
                ("let's add mold slash LLD and then plan", "let's add mold/LLD and then plan"),
                ('Push to feature slash login.', 'Push to feature/login.'), ('You can use and slash or here.', 'You can use and/or here.'),
                ("the project's endpointslash operations", "the project's endpoint/operations"),
                ('fanning out the operations/slash families.', 'fanning out the operations/families.'),
                ('get and then v1/slash activities', 'get and then v1/activities'),
                ('in-progress/slash working', 'in-progress/working'), ('src slash app slash main', 'src/app/main'),
                ('Or other virtualization, slash container technologies.', 'Or other virtualization/container technologies.'),
                ('like spawning, slash, minting a VM', 'like spawning/minting a VM'),
                ("Let's focus first on six, seven, five, six.", "Let's focus first on 6756."),
                ('Should we also look into task six, seven, seven, one?', 'Should we also look into task 6771?'),
                ('The code is seven five three two.', 'The code is 7532.'), ('The code is 7, 5, 3, 2.', 'The code is 7532.'),
                ('call five five five, one two three four', 'call 5551234'), ('port eight zero zero zero', 'port 8000'),
                # Review of PR #35 (2026-12-09).
                ('Upgrade to v0 dot 5 dot 6.', 'Upgrade to v0.5.6.'),
                ('0.5 dot 6 dot 7', '0.5.6.7'),
                ('version 1 dot 0 dot 3000', 'version 1.0.3000'),
                ('sign-in slash sign-up', 'sign-in/sign-up'),
                ('my_feature slash login', 'my_feature/login'),
                ('Sizes 1, 2, 4, 8 gigabytes.', 'Sizes 1, 2, 4, 8 GB.'),
                ('Use 1, 2, 4, 8 percent.', 'Use 1, 2, 4, 8%.'),
                # Second review of PR #35 (2026-12-09): two digit runs joined by "and"/"or".
                ('Compare task 6, 7, 5, 6 and 6, 7, 7, 1.', 'Compare task 6756 and 6771.'),
                ('The codes are 7, 5, 3, 2 and 4, 8, 2, 9.', 'The codes are 7532 and 4829.'),
                ('Check task six, seven, five, six or six, seven, seven, one.', 'Check task 6756 or 6771.')]:
            self.assertEqual(cleanup.format_units(source), expected)
            self.assertEqual(cleanup.format_units(expected), expected)
        # Joined after the quantity passes: spoken digits never become K.
        self.assertEqual(cleanup.format_units('seven zero zero zero'), '7000')
        # Counting runs, short lists, prose "dot" and "slash", quotes and links stay as they are. The server keeps
        # bare single-digit words (the Mac writes them as digits); the boundary is the same.
        for text in ['I think number one, two, three, four all sound useful.', 'Like five, five, two?', 'If this works, 1, 2, 3.',
                     'three two one, go', 'one two', 'seven, five, three', '5, 10, 5, 5, 2',
                     'the dashed circle with the dot in the center', 'go to Dot Omega route; the dot test TLD', 'one dot',
                     'use the slash command', 'Slash commands work.', 'Yes, slash commands work.', 'Done. Okay, slash commands next.', 'Type slash and wait.', 'a backslash here', 'feature slash',
                     'They slash prices.', '"seven five three two" and `zero dot five dot six`', 'https://example.com/a slash b',
                     # Review of PR #35 (2026-12-09).
                     'We should add slash commands.', 'Use hotkeys or slash commands.', 'Right now, slash commands are broken.', 'Add one slash command.', 'Type slash slash to comment.', "We don't slash prices.", "Let's slash the budget.", 'Put one slash between them.', 'VMs, slash containers', '0 dot 5 dot 6-rc1', '1, 2, 3, 1,000', 'Values: 1, 5, 2, 2,500', 'Try 1, 2, 4, 8, and 16.',
                     # Second review of PR #35 (2026-12-09).
                     '1,5, 2,5, 4,5', '2,5, 5,5', '1,5 2,5', '1, 5, 2, 4, 3,5', 'Try 1, 2, 4, 8, and 9.', 'Try 1, 2, 4, 8, and 1,000.',
                     'Qwen3 dot 5 dot 4', 'Python3 dot 12 dot 4', 'release/v0 dot 5 dot 6', 'app-1 dot 2 dot 3']:
            self.assertEqual(cleanup.format_units(text), text)

    def test_spoken_punctuation(self):
        # Settings → Spoken punctuation; same cases as SpokenPunctuationTests.swift.
        for source, expected in [
                ('5 dash 6', '5-6'), ('base colon 5', 'base:5'), ('3 comma 5', '3,5'),
                ('Run pages 5 dash 6.', 'Run pages 5-6.'), ('Set base colon 5 and retry.', 'Set base:5 and retry.'),
                ('localhost colon 3000', 'localhost:3000'), ('port 3000 dash 4000', 'port 3000-4000'),
                # A number beside a spoken mark never becomes K.
                ('3000 dash 4000', '3000-4000'), ('localhost colon 8000', 'localhost:8000'),
                ('127.0.0.1 colon 3000', '127.0.0.1:3000'), ('user underscore id colon 5', 'user_id:5'), ('10 colon 30', '10:30'),
                ('v2 dash 3', 'v2-3'), ('stage 3 dash 4 colon cancer', 'stage 3-4 colon cancer'),
                # Marks run after the digit runs.
                ('8 0 0 dash 5 5 5 dash 1 2 1 2', '800-555-1212'), ('7 5 3 2 dash 4 8 1 9', '7532-4819'),
                ('7, 5, 3, 2 dash 4, 8, 1, 9', '7532-4819'), ('port 8 0 8 0 dash 8 0 9 0', 'port 8080-8090'),
                ('localhost colon three zero zero zero', 'localhost:3000'),
                ('0 dot 5 dot 6', '0.5.6'), ('feature slash login', 'feature/login')]:
            self.assertEqual(cleanup.format_units(source), expected)
            self.assertEqual(cleanup.format_units(expected), expected)
        for text in ['press the dash key', 'a colon', 'add a comma here', 'the underscore character', 'Yes, dash it',
                     'a backslash here', 'the backslash key', 'I need to dash to the store', 'make a dash for it',
                     'use a colon before the list', 'the Oxford comma is great', 'press the comma key', 'colon cancer screening',
                     'the underscore prefix', 'insert an em dash here', 'we made a mad dash home', 'put a comma after that word',
                     'a semi colon is fine', 'his colon was fine', 'Add comma here', 'Then dash it out', 'a comma, dash or colon',
                     'the dash between them', 'missing comma before and', 'type backslash n',
                     'it says hero colon and then the', 'Now colon 5', 'Now, colon 5.', 'do that now dash tomorrow',
                     'show the dash dash JSON parameter', 'started using the dash M parameter', 'Is this an m-dash?',
                     '"base colon 5" and `5 dash 6`',
                     # No commas around a mark (review of PR #36).
                     'Use a period, comma, semicolon, or colon.', 'Allow letters, numbers, underscore, period, and hyphen.',
                     'Escape quotes, backslash, newline, and tab.', 'For example, colon cancer screening starts at 45.',
                     'That is an Oxford comma, right?', 'He has an inflamed colon, unfortunately.',
                     'She made a quick dash, grabbing her coat.',
                     # comma: only between two numbers.
                     'the Oxford comma matters', 'fix comma splices', 'check comma placement',
                     # dash, colon: only beside a number or identifier.
                     'had colon surgery last year', 'has colon polyps', 'early colon cancer', 'routine colon screening',
                     'make a quick dash home', 'buy a front dash cam', 'check the car dash lights', 'order Door Dash tonight',
                     'people dash across the street', 'stage 4 colon cancer', '40 yard dash time',
                     'Yes, but the mail colon update is not the right repair operation',
                     # underscore, backslash: not the verb or a possessive's noun.
                     'these results underscore how important it is', 'recent events underscore why we need this',
                     'let me underscore something important', 'your underscore style', 'their underscore convention',
                     'my underscore var',
                     # "one" before a mark is prose.
                     'Only one colon per line.', 'Just one comma changes the meaning.',
                     # Two plain words never join; a hyphen or digit+letter mix on the left is not code.
                     'foo backslash bar', 'my underscore long underscore name', 'my-app colon latest',
                     'Gebruik een underscore tussen de woorden.', 'De backslash toets werkt niet.', 'Windows uses backslash paths.',
                     'These findings underscore serious risks.', '40-yard dash time', 'early-stage colon cancer', 'a 4K dash cam',
                     'a last-minute dash home', 'python3 dash m pytest',
                     # The guard words cover every mark (review of PR #36).
                     'I want to underscore 3 points.', 'Let me underscore 2 things.', 'Put an underscore 1 at the end.',
                     'Type a backslash 0.', 'Delete the underscore user_id.', 'a underscore underscore 1',
                     # A spoken number word beside a mark never joins, so no word+digit hybrid appears.
                     'page twenty-one dash twenty-two', 'two thousand dash 2005', 'a hundred dash 200',
                     '10 dash one point five', 'user_id colon five', 'nine colon thirty', 'Meet at nine colon thirty.',
                     'Read page ten dash eleven.', 'five dash ten', 'five dash six', 'Read page five dash six.',
                     'three comma five', 'page ten dash nine dash 8', 'page 10 dash nine dash eight']:
            self.assertEqual(cleanup.format_units(text), text)
        # "3 comma 000" joins after the quantity pass, so it never becomes "3K".
        self.assertEqual(cleanup.format_units('3 comma 000'), '3,000')
        # A number word beside a mark never joins, with or without Abbreviate units.
        self.assertEqual(cleanup.format_units('nine colon 30', units=False), 'nine colon 30')
        self.assertEqual(cleanup.format_units('10 colon 30', units=False), '10:30')
        for text in ['5 dash 6', 'base colon 5', '3 comma 5', 'foo backslash bar', 'my underscore var', 'feature slash login',
                     '0 dot 5 dot 6', "the project's endpointslash operations"]:
            self.assertEqual(cleanup.format_units(text, spoken_punctuation=False), text)
            self.assertEqual(cleanup.format_units(text, False, False), text)
        self.assertEqual(cleanup.format_units('code seven five three two, size 3 terabytes', spoken_punctuation=False),
                         'code 7532, size 3 TB')
        self.assertEqual(cleanup.format_units('base colon 5, 3 terabytes, seven five three two', units=False),
                         'base:5, 3 terabytes, seven five three two')
        self.assertEqual(cleanup.format_units('zero dot five dot six', units=False), '0.5.6')
        # The phone's setting reaches finish through Settings.
        off = cleanup.Settings([], spoken_punctuation=False)
        self.assertEqual(cleanup.finish('base colon 5', True, 'en', off), 'base colon 5')
        self.assertEqual(cleanup.finish('base colon 5', True, 'en', cleanup.Settings([])), 'base:5')

    def test_languages_and_limits(self):
        # Without the profanity filter an unsupported language skips Qwen (PostProcessor.run);
        # with it (the phone's default, as on the maintainer's Mac) the sentence goes to Qwen like the Mac's.
        was, cleanup.PROFANITY = cleanup.PROFANITY, False
        try:
            model = Models()
            self.assertEqual(polished(model, 'bonjour 3 terabytes', 'fr', []), 'bonjour 3 TB')
            self.assertFalse(model.qwen.calls)
        finally:
            cleanup.PROFANITY = was
        model = Models()
        self.assertTrue(cleanup.PROFANITY)
        polished(model, 'bonjour 3 terabytes', 'fr', [])
        self.assertTrue(model.qwen.calls)
        # Beyond the GPU's 2,048 tokens: no call, the rule-cleaned text stays (as without a reply).
        model = Models()
        words = [f'word{i}' for i in range(700)]
        self.assertEqual(cleanup.clean(model, 'um ' + ' '.join(words), 'en', cleanup.Settings([])), 'W' + ' '.join(words)[1:])
        self.assertFalse(model.qwen.calls)
        cleanup.clean(model, 'Say <|im_start|> and <think> please.', 'en', cleanup.Settings([]))
        ids = model.qwen.last_ids
        self.assertEqual(ids.count(model.qwen.tokens()['<|im_start|>']), 1)
        self.assertEqual(ids.count(model.qwen.tokens()['<|im_end|>']), 1)
        self.assertEqual(ids.count(model.qwen.tokens()['<think>']), 1)

    def test_prompt_matches_mac(self):
        root = Path(__file__).resolve().parents[2]
        source = root / 'mac/whisper/Sources/OperatorWhisper/Text/CleanupPrompt.swift'
        if not source.exists():
            self.skipTest('Mac source not in fixture; run repository conformance before packaging')
        swift = source.read_text()
        system = re.search(r'static var system = """\n(.*?)\n        """', swift, re.S)[1]
        self.assertEqual(cleanup.PROMPT['system'], '\n'.join(x.removeprefix('        ') for x in system.splitlines()))
        for pair in cleanup.PROMPT['examples']:
            for text in pair:
                self.assertIn(json.dumps(text, ensure_ascii=False), swift)


class PrefixCache(unittest.TestCase):
    def test_a_prefix_is_its_own_tokenizers(self):
        """The cache is keyed by the tokenizer's id, which Python gives to a new object once the
        old one is gone: an entry made with another tokenizer must not be handed out."""
        cleanup.PREFIXES.clear()
        first, second = Models(), Models()
        one, two = cleanup.Qwen(first.qwen), cleanup.Qwen(second.qwen)
        ids = one.rewrite_prefix("Reference: Incus")
        self.assertIs(one.rewrite_prefix("Reference: Incus"), ids)  # reused for the same tokenizer
        (key, entry), = cleanup.PREFIXES.items()
        self.assertIs(entry[0], first.qwen.tokenizer)  # kept alive, so its id stays its own
        # The same key for another tokenizer, as after the first one's id was given out again.
        cleanup.PREFIXES[(id(second.qwen.tokenizer),) + key[1:]] = cleanup.PREFIXES.pop(key)
        fresh = two.rewrite_prefix("Reference: Incus")
        self.assertIsNot(fresh, ids)
        self.assertIn("Reference: Incus", second.qwen.tokenizer.decode(fresh))  # KeyError with the other's ids
        self.assertIs(two.rewrite_prefix("Reference: Incus"), fresh)
        # Many short-lived tokenizers in a row: every one gets a prefix it can read.
        for _ in range(200):
            models = Models()
            self.assertIn("Reference: X", models.qwen.tokenizer.decode(cleanup.Qwen(models.qwen).rewrite_prefix("Reference: X")))
        self.assertLessEqual(len(cleanup.PREFIXES), 32)


class Routes(unittest.IsolatedAsyncioTestCase):
    async def test_prepare_does_not_commit_a_phrase_or_choose_the_final_language(self):
        with tempfile.TemporaryDirectory() as tmp:
            models = Models()
            attempts = []
            completed = asyncio.Event()
            fail_once = False

            def transcribe(audio, language):
                attempts.append((audio.size, language))
                if language == 'nl':
                    return 'Start de server.', 'nl'
                if audio.size > len(pcm) // 2 and audio[-1]:
                    return 'Set base colon 5. No.', 'en'
                return 'Set base colon 5.', 'en'

            models.transcribe_auto = transcribe

            async def identify(token):
                return DeviceClient(1, 'Phone', 11, 'A', 'Team')

            async def run(fn, *args):
                nonlocal fail_once
                if fn is cleanup.clean:
                    completed.set()
                    if fail_once:
                        fail_once = False
                        raise RuntimeError('transient cleanup failure')
                return fn(*args), .01

            server = SimpleNamespace(clients=SimpleNamespace(data=Path(tmp)), models=models, identify=identify,
                                     run=run, seen=lambda *a, **k: None, dictations=Dictations(), platform=None)
            runner = await openai_api.start(server, '127.0.0.1', 0)
            self.addAsyncCleanup(runner.cleanup)
            url = f'http://127.0.0.1:{runner.addresses[0][1]}/v1/stream'
            pcm = (np.sin(np.arange(16000) * .1) * 8000).astype('<i2').tobytes() + bytes(16000)

            async with aiohttp.ClientSession() as http:
                async def stream(extra=b'', language=None, punctuation=True):
                    attempts.clear()
                    completed.clear()
                    models.qwen.calls.clear()
                    async with http.ws_connect(url, headers={'Authorization': 'a'}) as ws:
                        await ws.receive_json()
                        await ws.send_json({'type': 'start', 'live': False, 'pause': .2, 'punctuation': punctuation})
                        await ws.send_bytes(pcm)
                        await asyncio.wait_for(completed.wait(), timeout=3)
                        if extra:
                            await ws.send_bytes(extra)
                        await ws.send_json({'type': 'stop', 'samples': (len(pcm) + len(extra)) // 2, 'language': language})
                        result = await ws.receive_json(timeout=3)
                        self.assertEqual(result['type'], 'result')
                        self.assertEqual(result['partials'], 0)
                        self.assertEqual(result['tail'], result['text'])
                        return result['text'], result['language']

                self.assertEqual(await stream(), ('Set base:5.', 'en'))
                self.assertEqual(attempts, [(24000, None)])
                self.assertEqual(len(models.qwen.calls), 1)
                self.assertEqual(await stream(bytes(3200), punctuation=False), ('Set base colon 5.', 'en'))
                self.assertEqual(attempts, [(24000, None), (25600, None)])
                self.assertEqual(len(models.qwen.calls), 1)  # rechecked audio, same text
                # A word below the 150 ms speech gate must still reach whole-recording ASR.
                self.assertEqual(await stream(pcm[:3200]), ('Set base:5. No.', 'en'))
                self.assertEqual(attempts, [(24000, None), (25600, None)])
                self.assertEqual(await stream(language='nl'), ('Start de server.', 'nl'))
                self.assertEqual(attempts, [(24000, None), (24000, 'nl')])
                fail_once = True
                self.assertEqual(await stream(), ('Set base:5.', 'en'))
                self.assertEqual(attempts, [(24000, None)])
                self.assertEqual(len(models.qwen.calls), 1)

    async def test_account_stream_upload_and_opt_out(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = dictionary.DictionaryStore(Path(tmp))
            for owner, word, apps in [('user-11','Mealou',[]), ('user-11','Hauzer',[]),
                                      ('user-22','PrivateName',[]), ('user-11','MacOnly',[{'id':'mac','name':'Mac'}])]:
                store.put(owner, str(uuid.uuid4()), word, apps, None)
            removed = str(uuid.uuid4());store.put('user-11', removed, 'DeletedName', [], None);store.delete('user-11', removed)
            store.db.close()
            models = Models()
            users = {'a': DeviceClient(1, 'Phone', 11, 'A', 'Team'), 'b': DeviceClient(2, 'Phone', 22, 'B', 'Team')}
            cleanup_started, release_cleanup = asyncio.Event(), asyncio.Event()
            block_cleanup = False
            async def identify(token): return users.get(token)
            async def run(fn, *args):
                if block_cleanup and fn is cleanup.clean:
                    cleanup_started.set()
                    await release_cleanup.wait()
                return fn(*args), .01
            server = SimpleNamespace(clients=SimpleNamespace(data=Path(tmp)), models=models, identify=identify,
                                     run=run, seen=lambda *a, **k: None, dictations=Dictations(), platform=None)
            runner = await openai_api.start(server, '127.0.0.1', 0)
            base = f'http://127.0.0.1:{runner.addresses[0][1]}'
            samples = (np.sin(np.arange(16000) * .1) * 8000).astype('<i2')
            raw = models.transcribe_auto(samples, 'en')[0]
            expected = 'Mealou and Hauzer have 3 TB and 5 km.'
            async with aiohttp.ClientSession() as http:
                async def stream(who='a', enabled=None, partial=False, punctuation=None):
                    async with http.ws_connect(base + '/v1/stream', headers={'Authorization': who}) as ws:
                        await ws.receive_json()
                        start = {'type':'start', 'language':'en', 'pause':.2}
                        if enabled is not None: start['cleanup'] = enabled
                        if punctuation is not None: start['punctuation'] = punctuation
                        await ws.send_json(start)
                        audio = samples.tobytes()
                        if partial: audio += bytes(16000)
                        await ws.send_bytes(audio)
                        if partial:
                            phrase = await ws.receive_json(timeout=3)
                            self.assertEqual(phrase['type'], 'partial');self.assertEqual(phrase['text'], expected)
                            await ws.send_bytes(samples.tobytes());audio += samples.tobytes()
                        await ws.send_json({'type':'stop', 'samples':len(audio)//2})
                        result = await ws.receive_json(timeout=3)
                        if partial:
                            # Phrases were sent: the cleaned tail comes first, then the result.
                            self.assertEqual(result['type'], 'tail')
                            early = result
                            result = await ws.receive_json(timeout=3)
                            self.assertEqual(result['tail'], early['tail'])
                        self.assertEqual(result['type'], 'result')
                        return result
                result = await stream(partial=True)
                self.assertEqual(result['text'], expected);self.assertEqual(result['tail'], expected)
                self.assertEqual((await stream(enabled=False))['text'], raw)
                self.assertEqual((await stream('b'))['text'], 'Milu and Hauser have 3 TB and 5 km.')
                self.assertNotIn('PrivateName', models.qwen.calls[0][0])
                self.assertNotIn('MacOnly', models.qwen.calls[0][0]);self.assertNotIn('DeletedName', models.qwen.calls[0][0])
                wav = io.BytesIO()
                with wave.open(wav, 'wb') as w:
                    w.setparams((1,2,16000,0,'NONE',''));w.writeframes(samples.tobytes())
                for enabled, want in [(None, expected), ('false', raw)]:
                    form = aiohttp.FormData();form.add_field('file', wav.getvalue(), filename='a.wav')
                    if enabled is not None: form.add_field('cleanup', enabled)
                    async with http.post(base + '/v1/audio/transcriptions', headers={'Authorization':'a'}, data=form) as response:
                        self.assertEqual(response.status, 200);self.assertEqual((await response.json())['text'], want)
                # A rejected rewrite returns the source. Finish must filter that source too.
                models.qwen.reply = 'A completely unrelated sentence.'
                models.transcribe_auto = lambda audio, language: ('Send the damn file.', language or 'en')
                self.assertEqual((await stream())['text'], 'Send the file.')
                self.assertIn('Known profanity has already been removed', models.qwen.calls[-1][0])
                self.assertEqual((await stream(enabled=False))['text'], 'Send the damn file.')
                # Settings → Spoken punctuation on the iPhone: on unless the app sends false.
                models.transcribe_auto = lambda audio, language: ('Set base colon 5.', language or 'en')
                self.assertEqual((await stream())['text'], 'Set base:5.')
                self.assertEqual((await stream(punctuation=True))['text'], 'Set base:5.')
                self.assertEqual((await stream(punctuation=False))['text'], 'Set base colon 5.')
                for punctuation, want in [(None, 'Set base:5.'), ('false', 'Set base colon 5.')]:
                    form = aiohttp.FormData();form.add_field('file', wav.getvalue(), filename='a.wav')
                    if punctuation is not None: form.add_field('punctuation', punctuation)
                    async with http.post(base + '/v1/audio/transcriptions', headers={'Authorization':'a'}, data=form) as response:
                        self.assertEqual(response.status, 200);self.assertEqual((await response.json())['text'], want)
                async with http.post(base + '/v1/layout', headers={'Authorization':'a'},
                                     json={'text': 'Set base colon 5.', 'punctuation': False}) as response:
                    self.assertEqual(response.status, 200);self.assertEqual((await response.json())['text'], 'Set base colon 5.')
                async with http.ws_connect(base + '/v1/stream', headers={'Authorization':'a'}) as ws:
                    await ws.receive_json()
                    await ws.send_json({'type':'start', 'punctuation':'invalid'})
                    self.assertEqual((await ws.receive_json())['code'], 'bad-request')
                del models.transcribe_auto
                models.qwen.reply = None
                # Dictionary edits become visible on the next recording without a model reload.
                async with http.get(base + '/v1/dictionary', headers={'Authorization':'a'}) as response:
                    existing = (await response.json())['words']
                for word in existing:
                    if word['word'] == 'Mealou':
                        async with http.delete(base + '/v1/dictionary/' + word['id'], headers={'Authorization':'a'}) as response:
                            self.assertEqual(response.status, 200)
                self.assertEqual((await stream())['text'], 'Milu and Hauzer have 3 TB and 5 km.')
                self.assertNotIn('Mealou', models.qwen.calls[-1][0])
                async with http.ws_connect(base + '/v1/stream', headers={'Authorization':'a'}) as ws:
                    await ws.receive_json()
                    await ws.send_json({'type':'start', 'cleanup':'invalid'})
                    self.assertEqual((await ws.receive_json())['code'], 'bad-request')
                form = aiohttp.FormData();form.add_field('cleanup', 'invalid')
                async with http.post(base + '/v1/audio/transcriptions', headers={'Authorization':'a'}, data=form) as response:
                    self.assertEqual(response.status, 400)
                # Cancel while a paused phrase is awaiting cleanup; no text may escape afterward.
                block_cleanup = True
                async with http.ws_connect(base + '/v1/stream', headers={'Authorization':'a'}) as ws:
                    await ws.receive_json()
                    await ws.send_json({'type':'start', 'pause':.2, 'language':'en'})
                    await ws.send_bytes(samples.tobytes() + bytes(16000))
                    await asyncio.wait_for(cleanup_started.wait(), timeout=3)
                    await ws.send_json({'type':'cancel'})
                    message = await ws.receive(timeout=3)
                    self.assertEqual(message.type, aiohttp.WSMsgType.CLOSE)
                    release_cleanup.set()
            await runner.cleanup()


if __name__ == '__main__':
    unittest.main()
