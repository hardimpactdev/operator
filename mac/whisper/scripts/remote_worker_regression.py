#!/usr/bin/env python3
"""Real Worker/ServerClient requests against a loopback WebSocket peer (websockets 15.0.1).

Run instrument PACKAGE after worker_regression.py instrument PACKAGE, then build that disposable
package as documented there. Run check BINARY DATA RESOURCES WAV; speech alone is deterministic,
while routing, prompt tokenization, request dispatch, local fallback and Qwen are real.
"""
import hashlib
import json
import struct
import sys
import threading
from collections import OrderedDict
from pathlib import Path
from websockets.sync.server import serve
from worker_regression import Worker, replace


def instrument(root):
    path = root / 'Sources/OperatorWhisper/Worker.swift'
    source = path.read_text()
    source = replace(source, '        case "testState":', '''        case "testRemoteTokens":
            out.emit("testRemoteTokens", ["tokens": cleanupPrompt!.prompt.tokenizer.encode(testRaw)])
            return
        case "testState":''')
    path.write_text(source)


class Peer:
    def __init__(self):
        self.requests = []; self.prefixes = OrderedDict(); self.tokens = []; self.fail = False
        self.lock = threading.Lock()
        self.server = serve(self.handle, '127.0.0.1', 0)
        self.port = self.server.socket.getsockname()[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
    def handle(self, ws):
        assert ws.request.headers['Authorization'] == 'Bearer fixture'
        ws.send(json.dumps(dict(type='ready', protocol=1, server='fixture', models={})))
        for message in ws:
            if isinstance(message, bytes): continue
            request = json.loads(message); kind = request['type']
            reply = dict(type='result', id=request['id'], seconds=0.001)
            with self.lock:
                self.requests.append(request)
                if kind == 'prefix':
                    digest = hashlib.sha256(struct.pack('<'+'i'*len(request['ids']), *request['ids'])).hexdigest()[:32]
                    self.prefixes[digest] = request['ids']; self.prefixes.move_to_end(digest)
                    while len(self.prefixes) > 16: self.prefixes.popitem(last=False)
                    reply['prefix'] = digest
                elif kind == 'rewrite':
                    if request['prefix'] not in self.prefixes:
                        reply.update(type='error', code='unknown-prefix', message='send the prefix first')
                    elif self.fail:
                        reply.update(type='error', code='failed', message='injected rewrite failure')
                    else: reply['tokens'] = self.tokens
            ws.send(json.dumps(reply))
    def counts(self):
        with self.lock:
            return {kind:sum(r['type']==kind for r in self.requests) for kind in ('prefix','rewrite')}


def connect(w, p):
    w.ask('server', server=dict(enabled=True, address=f'ws://127.0.0.1:{p.port}', token='fixture'))
    while True:
        event = w.q.get(timeout=15)
        if event['type'] == 'serverStatus' and event['state'] == 'ready': break
    w.ask('ping', wanted='online')


def check(w, p):
    raw = 'Send the report to Sarah.'
    w.configure(raw=raw); w.load()
    p.tokens = w.ask('testRemoteTokens', wanted='testRemoteTokens')['tokens']
    connect(w, p)
    def transcribe(rid):
        result = w.transcribe(rid, postProcessing='qwen35-4b', dictionary=['Hauzer','Mealou'])
        w.check(result['text'] == raw, rid+' preserves final output')
        return result
    for name, language in [('auto','auto'), ('missing',None)]:
        before = p.counts()
        result = w.prepare(name, language=language) if language else w.ask(
            'prepareCleanup', wanted='cleanupPrepared', requestId=name, postProcessing='qwen35-4b',
            dictionary=['Hauzer','Mealou'], context='')
        print('PREP',name,json.dumps(result),flush=True)
        w.check(not result['prefilled'], name+' profanity prewarm is skipped')
        transcribe(name)
        after = p.counts()
        w.check(after['prefix']-before['prefix'] == (1 if name=='auto' else 0), name+' sends only the resolved prefix, reused across recordings')
        w.check(after['rewrite'] > before['rewrite'], name+' completes remotely')
    before = p.counts(); prep = w.prepare('fixed'); transcribe('fixed')
    w.check(prep['prefilled'] and p.counts()['prefix']==before['prefix'], 'fixed language still prepares and reuses registered prefix')
    # Force genuine bounded-cache eviction of the client's registered digest.
    with p.lock:
        for i in range(17): p.prefixes['unrelated-'+str(i)] = [i]
        while len(p.prefixes)>16: p.prefixes.popitem(last=False)
    before = p.counts(); transcribe('evicted')
    w.check(p.counts()['prefix']==before['prefix']+1 and p.counts()['rewrite']==before['rewrite']+2,
            'unknown-prefix re-registers once and retries without lost output')
    w.ask('server', server=dict(enabled=False)); w.ask('ping', wanted='online')
    before = p.counts(); connect(w,p); transcribe('reconnected')
    w.check(p.counts()['prefix']==before['prefix']+1,'reconnect registers the exact prefix again')
    p.fail=True; result=transcribe('server-failed'); p.fail=False
    w.check(result.get('server',{}).get('localCalls',0)>0,'remote failure uses real local Qwen fallback')
    # Reload the prompt without filtering: Auto preparation is useful again.
    w.ask('loadCleanup', wanted='cleanupLoaded', model='qwen35-4b', rewrite=True, profanityFilter=False)
    p.tokens=w.ask('testRemoteTokens',wanted='testRemoteTokens')['tokens']
    before=p.counts(); prep=w.prepare('unfiltered',language='auto'); transcribe('unfiltered')
    # Prefill is intentionally asynchronous. An immediate stop can race its acknowledgement
    # and re-register the same digest; this existing behavior is outside the optimization.
    registrations=[r['ids'] for r in p.requests if r['type']=='prefix'][before['prefix']:]
    w.check(prep['prefilled'] and 1 <= len(registrations) <= 2 and all(ids==registrations[0] for ids in registrations),
            'unfiltered Auto still prepares the same prefix used by the rewrite')
    # Disconnect: local skipped-prewarm ownership remains intact, including late cancellation.
    w.ask('server',server=dict(enabled=False)); w.ask('ping',wanted='online')
    w.load(); w.prepare('local-fixed'); transcribe('local-fixed'); retained=w.state()['reference']
    w.prepare('local-auto',language='auto')
    w.check(bool(retained) and w.state()['preparedFor']=='local-auto','local Auto skip retains cancel ownership')
    w.ask('discardPauses',requestId='local-auto'); w.ask('ping',wanted='online')
    w.check(w.state()['reference']=='','cancel invalidates retained local prefix')
    w.prepare('local-next'); transcribe('local-next')
    w.ask('discardPauses',requestId='local-auto'); w.ask('ping',wanted='online')
    w.check(bool(w.state()['reference']),'late cancel preserves next successful reference')


if __name__ == '__main__':
    if sys.argv[1]=='instrument': instrument(Path(sys.argv[2]))
    else:
        p=Peer(); w=Worker(*sys.argv[2:5])
        try:
            check(w,p)
            print(f'Remote Worker: {w.count} checks passed',flush=True)
        finally:
            print('WIRE',json.dumps(p.requests),flush=True)
            w.close(); p.server.shutdown()
