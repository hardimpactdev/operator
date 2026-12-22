"""Run: uv run --with websockets --with numpy --with aiohttp python3 engine/test_usage.py"""
import json
import struct
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from aiohttp.test_utils import TestClient, TestServer
from operator_server.admin_api import app
from operator_server.clients import ClientStore, DAYS_KEPT, today
from operator_server.platform import DeviceClient
from operator_server.server import Connection, OperatorServer


class UsageTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.data = Path(self.temp.name)
        self.store = ClientStore(self.data)
        self.server = OperatorServer(SimpleNamespace(deciders={}), self.store, 'test', 'admin')
        self.device = DeviceClient(1, 'Mac', 1, 'Nick', 'Personal')

    def tearDown(self):
        self.server.executor.shutdown()
        self.temp.cleanup()

    async def test_status_includes_devices_without_legacy_clients(self):
        self.server.seen(self.device, None, request=True, audio_seconds=12.5)
        async with TestClient(TestServer(app(self.server))) as http:
            response = await http.get('/admin/status', headers={'Authorization': 'Bearer admin'})
            self.assertEqual(response.status, 200)
            body = await response.json()
            self.assertEqual(body['clients'], 0)
            self.assertEqual(body['today'], {'day': today(), 'requests': 1, 'audio_seconds': 12.5})

    async def test_mixed_traffic_persists_and_survives_client_deletion(self):
        client, _ = self.store.create('Legacy', 'operator')
        self.server.seen(client, None, request=True, audio_seconds=3)
        self.server.seen(self.device, None, request=True, audio_seconds=7)
        self.store.delete(client)
        restored = ClientStore(self.data)
        self.assertEqual(restored.totals_for(today())['requests'], 2)
        self.assertEqual(restored.totals_for(today())['audio_seconds'], 10)

    async def test_frames_count_only_new_samples(self):
        connection = Connection(self.server, SimpleNamespace(remote_address=None), self.device)
        def frame(offset, count):
            return bytes([1, 1]) + b'a' + struct.pack('<II', offset, count) + bytes(count * 2)
        connection.receive_frame(frame(0, 8000))
        connection.receive_frame(frame(0, 8000))
        connection.receive_frame(frame(4000, 12000))
        self.server.seen(self.device, None, request=True)
        self.server.seen(self.device, None, request=True, dictation=True)
        self.assertEqual(self.store.totals_for(today())['audio_seconds'], 1)
        self.assertEqual(self.store.totals_for(today())['requests'], 2)

    async def test_small_frames_accumulate_without_rounding_loss(self):
        for _ in range(16000):
            self.server.seen(self.device, None, audio_seconds=1 / 16000)
        self.assertEqual(self.store.totals_for(today())['audio_seconds'], 1)

    async def test_legacy_daily_totals_migrate_once(self):
        client, _ = self.store.create('Legacy', 'operator')
        self.store.seen(client, None, request=True, audio_seconds=8)
        self.store.save()
        old = json.loads(self.store.path.read_text())
        del old['days']
        self.store.path.write_text(json.dumps(old))
        migrated = ClientStore(self.data)
        migrated.record_usage(request=True, audio_seconds=2)
        migrated.save()
        restored = ClientStore(self.data)
        self.assertEqual(restored.totals_for(today())['audio_seconds'], 10)
        self.assertEqual(restored.totals_for(today())['requests'], 2)

    async def test_day_rollover_and_retention(self):
        with patch('operator_server.clients.today', return_value='2026-10-06'):
            self.server.seen(self.device, None, request=True, audio_seconds=8)
        with patch('operator_server.clients.today', return_value='2026-10-07'):
            self.server.seen(self.device, None, request=True, audio_seconds=2)
        self.assertEqual(self.store.totals_for('2026-10-06')['audio_seconds'], 8)
        self.assertEqual(self.store.totals_for('2026-10-07')['audio_seconds'], 2)
        self.assertEqual(self.store.totals_for('2026-10-08')['audio_seconds'], 0)
        for i in range(DAYS_KEPT + 1):
            with patch('operator_server.clients.today', return_value=f'2027-{i:03d}'):
                self.store.record_usage(request=True)
        self.assertEqual(len(self.store.days), DAYS_KEPT)
        self.assertNotIn('2026-10-06', self.store.days)


if __name__ == '__main__':
    unittest.main()
