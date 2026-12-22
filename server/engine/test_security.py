"""Security regressions using HTTP, SQLite and ffmpeg; no GPU/model downloads."""
import ast
import asyncio
import io
import sqlite3
import tempfile
import unittest
import uuid
import wave
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import aiohttp
from aiohttp import web
from operator_server import notes, dictionary, openai_api, token_validation
from operator_server.platform import DeviceClient, Platform
from operator_server.store_scope import owner_for


class SyncSecurity(unittest.IsolatedAsyncioTestCase):
    async def test_private_routes(self):
        with tempfile.TemporaryDirectory() as folder:
            data = Path(folder)
            clients = {'a': DeviceClient(1, 'Mac', 11, 'Alice', 'Team'),
                       'a2': DeviceClient(2, 'iPhone', 11, 'Alice', 'Other team'),
                       'b': DeviceClient(3, 'Mac', 22, 'Bob', 'Team'),
                       'legacy': SimpleNamespace(id='legacy')}
            mirrored = []
            def mirror(*args, **kwargs):
                mirrored.append((args, kwargs))
                return True
            server = SimpleNamespace(clients=SimpleNamespace(data=data), platform=SimpleNamespace(add_transcript=mirror))
            async def authorized(request):
                return clients.get(request.headers.get('Authorization'))
            def error(status, message):
                return web.json_response({'error': message}, status=status)
            app = web.Application()
            notes.add_routes(app, server, authorized, error)
            dictionary.add_routes(app, server, authorized, error)
            runner = web.AppRunner(app); await runner.setup()
            await web.TCPSite(runner, '127.0.0.1', 0).start()
            base = f'http://127.0.0.1:{runner.addresses[0][1]}'
            try:
                async with aiohttp.ClientSession() as http:
                    for route, field, list_field in [('notes', 'text', 'notes'), ('dictionary', 'word', 'words')]:
                        item = str(uuid.uuid4()); url = f'{base}/v1/{route}'
                        async with http.put(url + '/' + item, json={field: 'Private'}, headers={'Authorization': 'a'}) as r:
                            self.assertEqual(r.status, 200)
                        for who in ('b', 'legacy'):
                            for query in ('', '?since=0'):
                                async with http.get(url + query, headers={'Authorization': who}) as r:
                                    self.assertEqual((await r.json())[list_field], [])
                            async with http.delete(url + '/' + item, headers={'Authorization': who}) as r:
                                self.assertEqual(r.status, 404)
                            async with http.put(url + '/' + item, json={field: 'Theirs'}, headers={'Authorization': who}) as r:
                                self.assertEqual(r.status, 200)
                        for who in ('a', 'a2'):
                            async with http.get(url, headers={'Authorization': who}) as r:
                                self.assertEqual((await r.json())[list_field][0][field], 'Private')
                        async with http.delete(url + '/' + item, headers={'Authorization': 'a2'}) as r:
                            self.assertEqual(r.status, 200)
                        async with http.get(url + '?since=0', headers={'Authorization': 'a'}) as r:
                            self.assertIsNotNone((await r.json())[list_field][0]['deleted_at'])
                    server.platform.saved_notes.queue_history(server.platform)
                    before = len(mirrored)
                    self.assertEqual(before, 2)
                    for _ in range(2):
                        async with http.get(base + '/v1/notes?since=0', headers={'Authorization': 'a'}) as r:
                            self.assertEqual(r.status, 200)
                    server.platform.saved_notes.queue_history(server.platform)
                    self.assertEqual(len(mirrored), before, 'GET must not queue history')
                    store = dictionary.DictionaryStore(data)
                    for i in range(dictionary.STORED_LIMIT):
                        store.put('user-11', str(uuid.uuid4()), f'word {i}', [], 'device-1')
                    async with http.put(base + '/v1/dictionary/' + str(uuid.uuid4()), json={'word': 'Overflow'}, headers={'Authorization': 'a'}) as r:
                        self.assertEqual(r.status, 409)
                    async with http.put(base + '/v1/dictionary/' + str(uuid.uuid4()), json={'word': 'word 0'}, headers={'Authorization': 'b'}) as r:
                        self.assertEqual(r.status, 200, 'limits and duplicates are private')
                    store.db.close()
            finally:
                await runner.cleanup()

    def test_migrate_only_proven_owner(self):
        with tempfile.TemporaryDirectory() as folder:
            data = Path(folder); db = sqlite3.connect(data / 'notes.sqlite3')
            db.execute('create table notes (id text primary key, text text, created_at real, updated_at real, deleted_at real, language text, audio_seconds real, client_id text)')
            db.executemany('insert into notes values (?, ?, 1, 1, null, null, null, ?)',
                           [('mine', 'Old text', 'device-1'), ('unknown', 'Unattributed', None), ('other', 'Private', 'device-3')])
            db.commit(); db.close()
            store = notes.NoteStore(data)
            self.assertEqual(store.list('user-11'), [])
            owner = owner_for(store, DeviceClient(1, 'Mac', 11, 'Alice', 'Team'))
            self.assertEqual([r['id'] for r in store.list(owner)], ['mine'])
            self.assertEqual([r['id'] for r in store.list(owner, since=10)], ['mine'], 'migration reaches incremental clients')
            self.assertEqual(store.list('user-22'), [])
            self.assertEqual(store.list('open')[0]['id'], 'unknown')
            self.assertIsNotNone(store.get('client:device-3', 'other'))
            store.db.close()
            reopened = notes.NoteStore(data)
            self.assertEqual(reopened.list('user-11')[0]['text'], 'Old text'); reopened.db.close()

    def test_dictionary_migration_preserves_apps_and_tombstones(self):
        with tempfile.TemporaryDirectory() as folder:
            data = Path(folder); db = sqlite3.connect(data / 'dictionary.sqlite3')
            db.execute('create table words (id text primary key, word text, apps text, updated_at real, deleted_at real, client_id text)')
            db.executemany('insert into words values (?, ?, ?, 1, ?, ?)', [
                ('mine', 'Qwen', '[{"id":"app","name":"App"}]', None, 'device-1'),
                ('deleted', '', '[]', 1, 'device-1'),
                ('legacy', 'Private', '[]', None, 'legacy'),
            ])
            db.commit(); db.close()
            store = dictionary.DictionaryStore(data)
            owner = owner_for(store, DeviceClient(1, 'Mac', 11, 'Alice', 'Team'))
            self.assertEqual(store.list(owner)[0]['apps'], [{'id': 'app', 'name': 'App'}])
            self.assertEqual(len(store.list(owner, since=10)), 2)
            self.assertEqual(store.live_count(owner), 1)
            self.assertFalse(store.duplicate('user-22', 'Qwen', 'new'))
            self.assertEqual(store.list('client:legacy')[0]['word'], 'Private')
            store.db.close()

    async def test_outbox_terminal_and_retryable_responses(self):
        status = 422; received = []
        async def receive(request):
            body = await request.json(); received.append(body['source_id'])
            return web.json_response({}, status=status if body['source_id'] == 'bad' else 200)
        app = web.Application(); app.router.add_post('/internal/transcripts', receive)
        runner = web.AppRunner(app); await runner.setup()
        await web.TCPSite(runner, '127.0.0.1', 0).start()
        platform = Platform(f'http://127.0.0.1:{runner.addresses[0][1]}', 'admin')
        try:
            for status in (400, 404, 410, 413, 422):
                platform.add_transcript(1, 'Invalid', source_id='bad'); platform.add_transcript(1, 'Valid', source_id='good')
                await platform.flush_transcripts()
                self.assertEqual(platform.transcripts.execute('select count(*) from outbox').fetchone()[0], 0)
                self.assertEqual(received[-1], 'good')
            for status in (401, 403, 429, 503):
                platform.add_transcript(1, 'Keep', source_id='bad'); await platform.flush_transcripts()
                self.assertEqual(platform.transcripts.execute('select count(*) from outbox').fetchone()[0], 1)
            status = 200; await platform.flush_transcripts()
            self.assertEqual(platform.transcripts.execute('select count(*) from outbox').fetchone()[0], 0)
        finally:
            await platform.http().close(); platform.transcripts.close(); await runner.cleanup()


class ModelValidation(unittest.TestCase):
    def method(self, filename, name, **namespace):
        # Execute the real method without importing GPU libraries or downloading models.
        tree = ast.parse((Path(__file__).parent / 'operator_server' / filename).read_text())
        method = next(n for cls in tree.body if isinstance(cls, ast.ClassDef) for n in cls.body if isinstance(n, ast.FunctionDef) and n.name == name)
        method.decorator_list = []
        module = ast.fix_missing_locations(ast.Module(body=[ast.ImportFrom(module='__future__', names=[ast.alias(name='annotations')], level=0), method], type_ignores=[]))
        exec(compile(module, filename, 'exec'), namespace)
        return namespace[name]

    def test_prefix_rejects_before_state_mutation(self):
        add = self.method('qwen_graph.py', 'add_prefix', token_ids=token_validation.token_ids, positions=token_validation.positions)
        state = SimpleNamespace(vocab_size=100, max_tokens=2048)
        for ids in ([1] * 2049, [-1], [100], [1.2], [True], []):
            with self.subTest(ids=ids[:3]), self.assertRaises(ValueError):
                add(state, 'key', ids)

    def test_every_array_checked_before_begin(self):
        state = SimpleNamespace(vocab_size=100, prefix_lengths={'key': 3})
        decide = self.method('models.py', 'decide', token_validation=token_validation)
        for ids, items in [([-1], [{'forced': [], 'allowed': [1]}]), ([1], [{'forced': [100], 'allowed': [1]}]), ([1], [{'forced': [], 'allowed': [-1]}]), ([1], [{'forced': [], 'allowed': []}]), ([1] * 2048, [{'forced': [], 'allowed': [1]}])]:
            with self.assertRaises(ValueError):
                decide(state, 'key', ids, items, .3)
        rewrite = self.method('models.py', 'rewrite', token_validation=token_validation)
        for ids, stop, drafts in [([100], [], []), ([1], [-1], []), ([1], [], [[100]]), ([1] * 2040, [], [])]:
            with self.assertRaises(ValueError):
                rewrite(state, 'key', ids, 8, stop, drafts)

    def test_valid_boundary_requests_and_invalid_thresholds(self):
        token_validation.token_ids([99] * 2048, 100)
        token_validation.decision([1] * 2047, [{'forced': [2], 'allowed': [0, 99]}], .3, 100, 0)
        token_validation.rewrite([1] * 2037, 8, [], [[0, 99]], 100, 3)
        for threshold in (float('nan'), float('inf'), -.1, 1.1):
            with self.assertRaises(ValueError):
                token_validation.decision([1], [{'forced': [], 'allowed': [1]}], threshold, 100, 3)
        add = self.method('models.py', 'add_prefix', token_validation=token_validation)
        for ids in ([1] * 2049, [-1], [100], [1.2], [True], []):
            with self.assertRaises(ValueError):
                add(SimpleNamespace(vocab_size=100), ids)

    def test_upload_limit_rejects_without_truncating(self):
        wav = io.BytesIO()
        with wave.open(wav, 'wb') as output:
            output.setparams((1, 2, 16000, 0, 'NONE', '')); output.writeframes(bytes(2 * 16000 * 2))
        with patch.object(openai_api, 'MAX_STREAM_SECONDS', 1), self.assertRaisesRegex(ValueError, 'exceeds'):
            openai_api.decode(wav.getvalue())

    def test_read_off_event_loop(self):
        import threading
        main_thread = threading.get_ident()
        class Upload:
            def read(self):
                if threading.get_ident() == main_thread:
                    raise AssertionError('read on event loop')
                return b'encoded'
        async def run():
            with patch.object(openai_api, 'decode', return_value='decoded'):
                result = await asyncio.get_running_loop().run_in_executor(None, openai_api.decode_upload, Upload())
                self.assertEqual(result, 'decoded')
        asyncio.run(run())


if __name__ == '__main__':
    unittest.main()
