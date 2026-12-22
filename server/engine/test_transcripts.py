"""Transcript delivery: durable retries, final streams, uploads, and saved recording updates.
Run with the same uv dependencies as test_protocol.py. No GPU required.
"""
import asyncio
import io
import tempfile
import wave
from pathlib import Path

import aiohttp
import numpy as np
from aiohttp import web

from operator_server.platform import DeviceClient, Platform
from operator_server import openai_api
from operator_server.notes import NoteStore
from operator_server.server import Dictations


class Models:
    def transcribe_auto(self, audio, language):
        return ('Finished recording', language or 'en')


class Server:
    def __init__(self, data, platform):
        self.platform = platform
        self.clients = type('Clients', (), {'data': data})()
        self.dictations = Dictations()
        self.models = Models()
        self.device = DeviceClient(4, 'Test iPhone', 7, 'User', 'Team')

    async def identify(self, token):
        return self.device if token == 'Bearer drd_test' else None

    async def run(self, function, *args):
        return function(*args), 0.25

    def seen(self, *args, **kwargs):
        pass


def saved_note_restarts(data):
    notes = NoteStore(data)
    notes.put('user-7', 'first', 'Imported', 'device-4')
    notes.put('open', 'legacy', 'Owner unknown', None)
    notes.put('user-7', 'deleted', 'Removed', 'device-4')
    notes.delete('user-7', 'deleted')
    platform = Platform('http://unused', 'admin', data)
    notes.enable_history(platform)
    # An outbox write failure leaves the pending snapshot in the same DB as the saved note.
    platform.transcripts.execute("""create trigger fail_insert before insert on outbox
        begin select raise(fail, 'simulated full disk'); end""")
    notes.put('user-7', 'new', 'First edit', 'device-4', history_device=4)
    notes.put('user-7', 'new', 'Latest edit', 'device-4', history_device=4)
    notes.queue_history(platform)
    assert notes.db.execute('select count(*) from pending_history').fetchone()[0] == 2
    platform.transcripts.execute('drop trigger fail_insert')
    notes.db.close()

    notes = NoteStore(data)
    notes.enable_history(platform)
    notes.queue_history(platform)
    rows = platform.transcripts.execute("select source_id, json_extract(body, '$.text') from outbox order by source_id")
    assert rows.fetchall() == [('saved-first', 'Imported'), ('saved-new', 'Latest edit')]
    with platform.transcripts:
        platform.transcripts.execute('delete from outbox')  # delivered
    notes.db.close()
    notes = NoteStore(data)
    notes.enable_history(platform)
    notes.queue_history(platform)
    assert not platform.transcripts.execute('select 1 from outbox').fetchall()
    notes.db.close()
    platform.transcripts.close()


async def main():
    with tempfile.TemporaryDirectory() as folder:
        data = Path(folder)
        saved_note_restarts(data)
        received = []
        fail = True

        async def receive(request):
            assert request.headers['Authorization'] == 'Bearer admin'
            if fail:
                return web.json_response({}, status=503)
            received.append(await request.json())
            return web.json_response({'id': 1})

        app = web.Application()
        app.router.add_post('/internal/transcripts', receive)
        runner = web.AppRunner(app)
        await runner.setup()
        await web.TCPSite(runner, '127.0.0.1', 0).start()
        url = f'http://127.0.0.1:{runner.addresses[0][1]}'
        platform = Platform(url, 'admin', data)
        server = Server(data, platform)
        platform.add_transcript(server.device.device_id, 'Original', source_id='saved-id')
        await platform.flush_transcripts()
        assert platform.transcripts.execute('select count(*) from outbox').fetchone()[0] == 1
        await platform.http().close()
        platform.transcripts.close()
        # A restart retains text. Replacing the same source sends only its newest text.
        platform = server.platform = Platform(url, 'admin', data)
        platform.add_transcript(server.device.device_id, 'Edited', source_id='saved-id')
        fail = False
        await platform.flush_transcripts()
        assert received[0]['text'] == 'Edited'
        assert platform.transcripts.execute('select count(*) from outbox').fetchone()[0] == 0

        engine = await openai_api.start(server, '127.0.0.1', 0)
        base = f'http://127.0.0.1:{engine.addresses[0][1]}'
        headers = {'Authorization': 'Bearer drd_test'}
        samples = (np.sin(np.arange(16000) * 0.1) * 8000).astype('<i2')
        async with aiohttp.ClientSession(headers=headers) as http:
            async with http.ws_connect(base + '/v1/stream') as ws:
                await ws.receive_json()
                await ws.send_json({'type': 'start', 'cleanup': False})
                await ws.send_bytes(samples.tobytes())
                await ws.send_json({'type': 'stop', 'samples': len(samples)})
                assert (await ws.receive_json())['type'] == 'result'
            await platform.flush_transcripts()
            assert len(received) == 2 and received[-1]['text'] == 'Finished recording'
            assert received[-1]['device_id'] == 4 and received[-1]['audio_seconds'] == 1.0
            assert received[-1]['transcription_seconds'] == 0.25
            async with http.ws_connect(base + '/v1/stream') as ws:
                await ws.receive_json()
                await ws.send_bytes(samples.tobytes())
                await ws.send_json({'type': 'cancel'})
            await platform.flush_transcripts()
            assert len(received) == 2, 'cancelled streams must not create transcripts'

            wav = io.BytesIO()
            with wave.open(wav, 'wb') as audio:
                audio.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
                audio.writeframes(samples.tobytes())
            form = aiohttp.FormData()
            form.add_field('cleanup', 'false')
            form.add_field('file', wav.getvalue(), filename='recording.wav', content_type='audio/wav')
            async with http.post(base + '/v1/audio/transcriptions', data=form) as response:
                assert response.status == 200
            await platform.flush_transcripts()
            assert len(received) == 3 and received[-1]['audio_seconds'] == 1.0
            note_id = '0b6f7c3e-8d1a-4c2b-9e4f-1a2b3c4d5e6f'
            for text in ['Saved recording', 'Edited recording']:
                async with http.put(base + '/v1/notes/' + note_id, json={'text': text}) as response:
                    assert response.status == 200
            await platform.flush_transcripts()
            assert len(received) == 4 and received[-1]['text'] == 'Edited recording'
            assert received[-1]['source_id'] == 'saved-' + note_id
        await engine.cleanup()
        await platform.http().close()
        platform.transcripts.close()
        await runner.cleanup()
    print('Transcript delivery checks: passed')


asyncio.run(main())
