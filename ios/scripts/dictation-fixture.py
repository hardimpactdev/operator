#!/usr/bin/env python3
"""Local protocol fixture. Synthetic text only; no models, credentials or live service.
The real iOS DictationStream sends start/PCM/stop over a real WebSocket.
Controls hold a result until explicitly released, avoiding timing guesses in tests.

The harness gives each dictation its own server address, /run/<run>/<request>, so every event names
the harness request it belongs to ("request"), whether or not an earlier stream ever connected.
A reset names the current run; events of an earlier run are dropped. /fixture/await answers when a
request recorded an event. A stream records "result" only after its send succeeded, and "closed"
last: after "closed", the request's events are complete.
"""
import argparse
import base64
import hashlib
import json
import re
import struct
import threading
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

lock = threading.Condition()  # notified with every record
records = []
run = None
config = {}
release = threading.Event()
release.set()
# hold_final: after the early tail, the final result waits for /fixture/release_final.
final_release = threading.Event()
final_release.set()
# hold_upgrade: the socket of this request number opens only after /fixture/release_upgrade.
upgrade_release = threading.Event()
upgrade_release.set()
# hold_record: this request number's sent result is recorded only after /fixture/release_record.
record_release = threading.Event()
record_release.set()
gates = {'hold': release, 'hold_final': final_release, 'hold_upgrade': upgrade_release, 'hold_record': record_release}

def form_field(body: bytes, content_type: str, name: str):
    """A text field of a multipart body (the fixture reads only small fields)."""
    if 'boundary=' not in content_type:
        return None
    boundary = content_type.split('boundary=', 1)[1].strip().encode()
    for part in body.split(b'--' + boundary):
        head, _, value = part.partition(b'\r\n\r\n')
        if f'name="{name}"'.encode() in head:
            return value.rstrip(b'\r\n-').decode(errors='replace')
    return None


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def parse_request(self):
        """Takes the harness address prefix off the path: the run and request it names."""
        if not super().parse_request():
            return False
        self.run = self.request_number = None
        address = re.match(r'/run/([^/]+)/(\d+)(/.*)', self.path)
        if address:
            self.run, self.request_number, self.path = address[1], int(address[2]), address[3]
        return True

    def record(self, event, **fields):
        with lock:
            if self.run != run:
                return  # a late event of an earlier test
            records.append(dict(event=event, request=self.request_number, **fields))
            lock.notify_all()

    def await_event(self, request, event, timeout):
        """The records once `request` recorded `event`; 504 with what there is after `timeout` s."""
        with lock:
            found = lock.wait_for(lambda: any(r['request'] == request and r['event'] == event for r in records), timeout)
            snapshot = records.copy()
        self.json(snapshot, 200 if found else 504)

    def json(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        global config, run
        data = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        if self.path == '/fixture/config':
            config = json.loads(data)
            for option, gate in gates.items():
                gate.clear() if config.get(option) else gate.set()
            self.json({})
        elif self.path == '/fixture/await':
            self.await_event(**json.loads(data))
        elif self.path == '/fixture/release':
            for gate in gates.values():
                gate.set()
            self.json({})
        elif self.path == '/fixture/release_final':
            final_release.set()
            self.json({})
        elif self.path == '/fixture/release_upgrade':
            upgrade_release.set()
            self.json({})
        elif self.path == '/fixture/release_record':
            record_release.set()
            self.json({})
        elif self.path == '/fixture/reset':
            with lock:
                records.clear()
                config = {}
                run = json.loads(data or b'{}').get('run')
            for gate in gates.values():
                gate.set()
            self.json({})
        elif self.path == '/v1/audio/transcriptions':
            self.record('upload-success' if config.get('upload_success') else 'upload-error')
            if config.get('upload_success'):
                # upload_variant: the whole recording transcribed again differs from the streamed
                # phrase in case and punctuation, as a second pass over the audio can.
                # upload_list: the recording goes on with a list, for the layout of its remainder.
                text = ('Alpha phrase, beta tail.' if config.get('upload_variant')
                        else 'Alpha phrase. I want apples, pears and plums.' if config.get('upload_list')
                        else 'Alpha phrase. Beta tail.')
                self.record('upload-options', layout=form_field(data, self.headers.get('Content-Type', ''), 'layout'),
                            style=form_field(data, self.headers.get('Content-Type', ''), 'style'))
                asked = form_field(data, self.headers.get('Content-Type', ''), 'layout') == 'true'
                self.json({'text': text, 'language': 'en', 'layout': asked and not config.get('layout_unchanged'), 'layoutRequested': asked})
            else:
                self.json({'error': {'message': 'Synthetic server failure'}}, 503)
        elif self.path == '/v1/layout':
            # The layout of the text after what was typed (its context): the list laid out.
            body = json.loads(data)
            self.record('layout', text=body.get('text'), context=body.get('context'), style=body.get('style'))
            # layout_paragraph: the laid-out remainder starts a new paragraph after the typed text.
            laid = str(body.get('text', '')).replace('I want apples, pears and plums.', ('\n\n' if config.get('layout_paragraph') else '') + 'I want:\n- apples\n- pears\n- plums')
            self.json({'text': laid, 'language': 'en', 'layout': laid != body.get('text'), 'layoutRequested': True})
        else:
            self.json({}, 404)

    def do_GET(self):
        if self.path == '/fixture/records':
            with lock:
                snapshot = records.copy()
            self.json(snapshot)
        elif self.path == '/health':
            self.json({'ok': True})
        elif self.path == '/v1/stream':
            if config.get('refuse_stream'):
                # The socket cannot open (a server or network that refuses it): the app uploads.
                self.record('stream-refused')
                self.json({}, 503)
                return
            self.websocket()
        else:
            self.json({}, 404)

    def websocket(self):
        self.record('upgrade')
        if config.get('hold_upgrade') == self.request_number and not upgrade_release.wait(15):
            raise TimeoutError('test did not release the upgrade')
        accept = base64.b64encode(hashlib.sha1((self.headers['Sec-WebSocket-Key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()
        try:
            self.send_response(101)
            self.send_header('Upgrade', 'websocket')
            self.send_header('Connection', 'Upgrade')
            self.send_header('Sec-WebSocket-Accept', accept)
            self.end_headers()
        except (BrokenPipeError, ConnectionResetError):
            # The client cancelled before its socket opened: this stream never connected.
            self.record('disconnect')
            self.record('closed')
            self.close_connection = True
            return
        with lock:
            identity = 1 + sum(r['event'] == 'connect' for r in records)
            options = config.copy()
            self.record('connect', id=identity)
        def record(event, **fields):
            self.record(event, id=identity, **fields)
        def send(obj):
            payload = json.dumps(obj).encode()
            header = bytes([129, len(payload)]) if len(payload) < 126 else bytes([129, 126]) + struct.pack('!H', len(payload))
            self.wfile.write(header + payload)
            self.wfile.flush()
        audio = bytearray()
        partial_sent = False
        language = 'en'
        start_options = {}
        try:
            send({'type': 'ready'})
            while True:
                header = self.rfile.read(2)
                if len(header) != 2: break
                opcode, length = header[0] & 15, header[1] & 127
                if length == 126: length = struct.unpack('!H', self.rfile.read(2))[0]
                if length == 127: length = struct.unpack('!Q', self.rfile.read(8))[0]
                mask = self.rfile.read(4) if header[1] & 128 else b''
                payload = self.rfile.read(length)
                if mask: payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
                if opcode == 8: break
                if opcode == 2:
                    audio.extend(payload)
                    # `live: false` (Stream text off): no phrase and no tail, as the server.
                    # old_quiet: a server from builds 37 to 43, which still sent them.
                    if (options.get('partial') and not partial_sent and len(audio) >= 12800
                            and (start_options.get('live') is not False or options.get('old_quiet'))):
                        partial_sent = True
                        send({'type':'partial', 'text':'Alpha phrase.', 'language':language, 'seq':1, 'samples':6400})
                        record('partial', seq=1, samples=6400)
                        if options.get('duplicate_partial'):
                            send({'type':'partial', 'text':'Alpha phrase.', 'language':language, 'seq':1, 'samples':6400})
                elif opcode == 1:
                    command = json.loads(payload)
                    if command['type'] == 'start':
                        start_options = command
                        record('start', layout=command.get('layout'), style=command.get('style'), live=command.get('live'))
                    if command['type'] == 'stop':
                        count = len(audio) // 2
                        record('stop', samples=count, expected=command['samples'], audioSHA256=hashlib.sha256(audio).hexdigest())
                        assert count == command['samples']
                        if not release.wait(15): raise TimeoutError('test did not release result')
                        if options.get('error'):
                            send({'type': 'error', 'message': 'Synthetic server failure'})
                            record('error')
                        else:
                            # tail_newline: the tail starts a new paragraph (a laid-out tail can).
                            tail = '\n\nBeta tail.' if options.get('tail_newline') else 'Beta tail.'
                            # After phrases, the server sends the tail first (old_server: it does not).
                            if partial_sent and not options.get('old_server'):
                                message = {'type': 'tail', 'tail': tail, 'language': language, 'partials': 1, 'seconds': 0.01,
                                           'layout': False, 'layoutRequested': bool(start_options.get('layout'))}
                                if start_options.get('live') is False:
                                    message['text'] = 'Alpha phrase. Beta tail. Thank you.'  # joined, with a stray closing
                                send(message)
                                record('tail', chars=len(tail), whole='text' in message)
                            if not final_release.wait(15): raise TimeoutError('test did not release the final result')
                            if partial_sent and not options.get('old_server') and options.get('final_error'):
                                send({'type': 'error', 'message': 'Synthetic final failure'})
                                record('error')
                                break
                            # The words said: a phrase and a tail (`partial`), sent live or not.
                            # Stream text off: the whole text, laid out when asked, as the server.
                            spoke = options.get('partial') and len(audio) >= 12800
                            quiet = start_options.get('live') is False
                            text = (('Alpha phrase:\n- beta\n- tail' if quiet and start_options.get('layout') else
                                     'Alpha phrase.' + (' ' if tail[0] != '\n' else '') + tail) if spoke else f'Fixture dictation {identity}')
                            # final_text: the whole recording heard differently from the phrases
                            # ("" when it had no words). final_no_text: a result without its text
                            # field (malformed).
                            if 'final_text' in options:
                                text = options['final_text']
                            # layout_unchanged: the layout ran and left the text as it was.
                            asked = bool(start_options.get('layout'))
                            result = {'type': 'result', 'text': text, 'tail': tail if partial_sent else text, 'language': language, 'partials': 1 if partial_sent else 0, 'duration': count / 16000,
                                      'layout': asked and not options.get('layout_unchanged'), 'layoutRequested': asked}
                            if options.get('final_no_text'):
                                del result['text']
                            send(result)
                            if options.get('hold_record') == self.request_number and not record_release.wait(15): raise TimeoutError('test did not release the record')
                            record('result', chars=len(text))
                        break
        except (BrokenPipeError, ConnectionResetError):
            record('disconnect')
        finally:
            record('closed')
            self.close_connection = True

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--port', type=int, default=18765)
    parser.add_argument('--ready-file', type=Path)
    args = parser.parse_args()
    server = ThreadingHTTPServer(('127.0.0.1', args.port), Handler)
    if args.ready_file:
        args.ready_file.write_text(str(server.server_port))
    server.serve_forever()
