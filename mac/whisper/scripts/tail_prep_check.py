#!/usr/bin/env python3
"""Tail preparation through the worker's real protocol, with the real models.

  tail_prep_check.py BINARY MODELS [--speech KEY] [--cleanup KEY] [--resources DIR] [--scratch DIR]

Starts BINARY twice, with tail preparation (the default) and with OPERATOR_TAIL_PREP=off, and
sends both the requests the app sends for a dictation: prepareSpeech, prepareCleanup, prepareTail
(the stop's request without audio), the recording on fd 3 in real time, then transcribe. Every
case must give the same text with and without tail preparation, and:

  pause       a silence before the stop: a tail pass ran, the stop transcribed the final audio
              and made no cleanup call
  resumed     speech after the silence: the stale preparation is not used
  settings    the stop names another app than prepared: the stop cleans again
  dictionary  the stop names other Dictionary words: everything prepared is dropped
  cancelled   a discarded recording leaves nothing behind; the next dictation is prepared
  cancel race recordings discarded and released just as a tail pass starts: the worker answers at
              once (a stale pass never waits for released audio) and logs no failed pass
  restarted   a worker without the recording's language route (it restarted) prepares nothing
              until the app sends prepareSpeech again, then prepares as usual
  in flight   stops 0.20-0.45 s into the silence, while a tail pass runs: same text, short wait
  sessions    two recordings at once, each under its own request ID

Speech comes from `say`, over a steady noise floor. Needs the cached speech and cleanup models
(MODELS: the app data folder's `models`). The timed part holds /tmp/nick-gpu-bench.lock.
"""
import argparse, fcntl, json, os, queue, random, re, struct, subprocess, sys, tempfile, threading, time, uuid, wave
from pathlib import Path

LOCK = '/tmp/nick-gpu-bench.lock'
PACKET = 640
FIRST = 'Please send the report to the team before Friday.'
SECOND = 'Then update the ticket and close it today.'


def say(text, folder):
    path = Path(folder) / 'say.wav'
    subprocess.run(['say', '-o', str(path), '--file-format=WAVE', '--data-format=LEI16@16000', text], check=True)
    with wave.open(str(path)) as w: data = w.readframes(w.getnframes())
    values = list(struct.unpack('<%dh' % (len(data) // 2), data))
    loud = [i for i, v in enumerate(values) if abs(v) > 300]
    return values[max(0, loud[0] - 320):loud[-1] + 320]


def recording(parts, rng):
    """Speech and silences (seconds) in order, over a noise floor; 16-bit PCM bytes."""
    samples = []
    for part in parts: samples += [0] * int(part * 16000) if isinstance(part, float) else part
    noisy = [max(-32768, min(32767, int(v + rng.gauss(0, 0.0015 * 32768)))) for v in samples]
    return struct.pack('<%dh' % len(noisy), *noisy)


class Worker:
    def __init__(self, name, binary, models, resources, scratch, tail):
        self.name = name
        data = Path(scratch) / f'data-{name}'; data.mkdir(parents=True, exist_ok=True)
        (data / 'models').symlink_to(models)
        env = {k: v for k, v in os.environ.items() if not k.startswith('OPERATOR_')}
        env.update(OPERATOR_SPEECH_RESOURCES=str(resources), OPERATOR_MODEL_BASE_URL='http://127.0.0.1:9', HF_ENDPOINT='http://127.0.0.1:9')
        if not tail: env['OPERATOR_TAIL_PREP'] = 'off'
        rfd, self.wfd = os.pipe()
        # The worker reads audio on fd 3. The shell makes it from the pipe: Python closes every
        # descriptor outside `pass_fds` after a `preexec_fn`, also one it duplicated there.
        self.p = subprocess.Popen(['/bin/sh', '-c', f'exec "$0" "$1" 3<&{rfd}', str(binary), str(data)], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1, env=env, pass_fds=(rfd,))
        os.close(rfd)
        os.set_blocking(self.wfd, False)
        self.q = queue.Queue(); self.errors = []
        threading.Thread(target=self._out, daemon=True).start()
        threading.Thread(target=self._err, daemon=True).start()

    def _out(self):
        for line in self.p.stdout:
            try: self.q.put((time.perf_counter(), json.loads(line)))
            except Exception: pass
        self.q.put((time.perf_counter(), {'type': 'EOF'}))

    def _err(self):
        for line in self.p.stderr: self.errors.append(line)

    def send(self, message):
        self.p.stdin.write(json.dumps(message) + '\n'); self.p.stdin.flush()

    def until(self, kind, rid=None, timeout=300):
        deadline = time.monotonic() + timeout
        while True:
            at, d = self.q.get(timeout=max(0.1, deadline - time.monotonic()))
            if d['type'] in ('EOF', 'error', 'cleanupError'): raise RuntimeError(f"{self.name}: {d}")
            if d['type'] == kind and (rid is None or d.get('requestId') == rid): return at, d

    def load(self, speech, cleanup):
        self.until('online')
        self.send(dict(action='load', model=speech, detector='none', voiceCommands=False)); self.until('loaded')
        self.send(dict(action='loadCleanup', model=cleanup, decisionContext=True, rewrite=True, profanityFilter=True))
        self.until('cleanupLoaded')

    def release(self, rid):
        """The drop frame operator-native sends when a recording is released."""
        name = rid.encode()
        os.write(self.wfd, bytes([2, len(name)]) + name + struct.pack('<II', 0, 0))

    def frame(self, rid, offset, pcm):
        name = rid.encode()
        packet = memoryview(bytes([1, len(name)]) + name + struct.pack('<II', offset, len(pcm) // 2) + pcm)
        deadline = time.monotonic() + 5
        while packet:
            try: packet = packet[os.write(self.wfd, packet):]
            except BlockingIOError:
                if time.monotonic() > deadline: raise RuntimeError(f'{self.name}: the worker does not read its audio')
                time.sleep(0.002)

    def kill(self):
        if self.p.poll() is None: self.p.kill()


class Dictation:
    """One recording as the app runs it: its requests, then its audio in real time."""

    def __init__(self, worker, args, pcm, prepared=None, stop=None, prepare=True, route=True):
        self.w, self.pcm, self.id = worker, pcm, uuid.uuid4().hex[:16]
        base = dict(model=args.speech, language='en', requestId=self.id, context='', dictionary=['Friday'], postProcessing=args.cleanup,
                    cleanupEnabled=True, termFix=True, pauseTranscription=True)
        self.prepared = dict(base, **(prepared or {}))
        self.stop = dict(base, **(stop or {}))
        if route: worker.send(dict(action='prepareSpeech', requestId=self.id, language='en'))
        worker.send(dict(action='prepareCleanup', requestId=self.id, postProcessing=args.cleanup, language='en',
                         dictionary=self.prepared['dictionary'], context=''))
        if prepare: worker.send(dict(self.prepared, action='prepareTail', samples=0))
        self.position = 0
        self.before = len(worker.errors)

    def stream(self, start, until=None):
        """Sends the packets due by `until` (a perf_counter time; None: all), paced from `start`."""
        n = len(self.pcm) // 2
        while self.position < n:
            count = min(PACKET, n - self.position)
            due = start + (self.position + count) / 16000
            if until is not None and due > until: return False
            delay = due - time.perf_counter()
            if delay > 0: time.sleep(delay)
            self.w.frame(self.id, self.position, self.pcm[self.position * 2:(self.position + count) * 2])
            self.position += count
        return True

    def finish(self):
        sent = time.perf_counter()
        self.w.send(dict(self.stop, action='transcribe', samples=self.position, speechEnd=self.position))
        at, d = self.w.until('result', self.id, timeout=120)
        waited = 0.0
        for line in self.w.errors[self.before:]:
            m = re.search(r'stop %s: .*waited ([\d.]+) s' % self.id, line)
            if m: waited = float(m.group(1))
        stats = d.get('pauseTranscription') or {}
        return dict(text=d.get('text', ''), seconds=at - sent, waited=waited, tail=stats.get('tail') or {},
                    cleanupStop=(d.get('cleanup') or {}).get('stopSeconds'), asrStop=stats.get('stopTranscribeSeconds'),
                    reusedPass=stats.get('reusedPass'))


def run(worker, args, pcm, cut=None, **options):
    """A whole dictation; `cut`: stop after this many seconds of the recording."""
    d = Dictation(worker, args, pcm if cut is None else pcm[:int(cut * 16000) * 2], **options)
    d.stream(time.perf_counter() + 0.05)
    return d.finish()


def main():
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser()
    parser.add_argument('binary'); parser.add_argument('models')
    parser.add_argument('--speech', default='cohere-transcribe'); parser.add_argument('--cleanup', default='gemma4-e4b')
    parser.add_argument('--resources', default=str(root / 'Resources')); parser.add_argument('--scratch')
    args = parser.parse_args()
    scratch = Path(args.scratch or tempfile.mkdtemp(prefix='tail-prep-check-')); scratch.mkdir(parents=True, exist_ok=True)
    rng = random.Random(5)
    first, second = say(FIRST, scratch), say(SECOND, scratch)
    paused = recording([0.3, first, 0.9], rng)
    resumed = recording([0.3, first, 0.6, second, 0.06], rng)
    speech_end = 0.3 + len(first) / 16000
    failures, rows = [], []

    def check(case, ok, detail):
        rows.append((case, 'ok' if ok else 'FAILED', detail))
        if not ok: failures.append(case)

    lock = open(LOCK, 'a')
    workers = {}
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        for name, tail in (('on', True), ('off', False)):
            workers[name] = Worker(name, Path(args.binary).resolve(), Path(args.models).resolve(), Path(args.resources).resolve(), scratch, tail)
            workers[name].load(args.speech, args.cleanup)
        on, off = workers['on'], workers['off']
        for w in (on, off): run(w, args, paused)  # warm, unmeasured

        def both(pcm, **options):
            return run(on, args, pcm, **options), run(off, args, pcm, **options)

        a, b = both(paused)
        check('pause', a['text'] == b['text'] and a['text'] != '' and a['tail'].get('passes', 0) >= 1 and a['tail'].get('match') is True
              and a['tail'].get('stopCleanupCalls') == 0 and (a['cleanupStop'] or 0) == 0 and (a['asrStop'] or 0) > 0
              and b['tail'].get('passes') == 0 and (b['cleanupStop'] or 0) > 0,
              f"same text; tail passes {a['tail'].get('passes')}, stop cleanup calls {a['tail'].get('stopCleanupCalls')} "
              f"(off: {b['tail'].get('stopCleanupCalls')}), stop {a['seconds'] * 1000:.0f} ms (off {b['seconds'] * 1000:.0f} ms), "
              f"Cohere at the stop {(a['asrStop'] or 0) * 1000:.0f} ms")

        a, b = both(resumed)
        check('resumed', a['text'] == b['text'] and a['tail'].get('passes', 0) >= 1 and a['tail'].get('match') is not True
              and a['tail'].get('stopCleanupCalls', 0) >= 1 and len(a['text'].split()) > len(FIRST.split()),
              f"same text ({len(a['text'].split())} words); tail passes {a['tail'].get('passes')}, match {a['tail'].get('match')}, "
              f"stop cleanup calls {a['tail'].get('stopCleanupCalls')}")

        app = dict(name='Mail', id='com.apple.mail', category='public.app-category.productivity', title='Re: launch')
        a, b = both(paused, prepared=dict(app=app, appTerms=['Friday']), stop=dict(app=dict(app, name='Notes', id='com.apple.Notes'), appTerms=['Friday']))
        check('settings', a['text'] == b['text'] and a['tail'].get('cleaned', 0) >= 1 and a['tail'].get('match') is True
              and a['tail'].get('stopCleanupCalls', 0) >= 1 and (a['cleanupStop'] or 0) > 0,
              f"same text; the tail pass cleaned {a['tail'].get('cleaned')}, the stop still made {a['tail'].get('stopCleanupCalls')} cleanup call(s)")

        a, b = both(paused, stop=dict(dictionary=['Friday', 'Operator']))
        check('dictionary', a['text'] == b['text'] and a['tail'].get('passes') == 0 and a['tail'].get('stopCleanupCalls', 0) >= 1,
              f"same text; nothing prepared survived (tail passes counted at the stop {a['tail'].get('passes')}), "
              f"stop cleanup calls {a['tail'].get('stopCleanupCalls')}")

        # Cancelled: the recording is discarded in its silence; later audio for it starts nothing.
        d = Dictation(on, args, paused)
        start = time.perf_counter() + 0.05
        d.stream(start, until=start + speech_end + 0.45)
        on.send(dict(action='discardPauses', requestId=d.id))
        d.stream(start)
        time.sleep(0.3)
        log = len(on.errors)
        a, b = both(paused)
        stray = [l for l in on.errors[log:] if d.id in l]
        check('cancelled', a['text'] == b['text'] and a['tail'].get('stopCleanupCalls') == 0 and a['tail'].get('passes', 0) >= 1 and not stray,
              f"the next dictation: same text, tail passes {a['tail'].get('passes')}, stop cleanup calls {a['tail'].get('stopCleanupCalls')}")

        # Cancel race: the discard and the release land while a tail pass is scheduled or running.
        answers, log = [], len(on.errors)
        for offset in (0.18, 0.20, 0.22, 0.24, 0.27, 0.30):
            d = Dictation(on, args, paused)
            start = time.perf_counter() + 0.05
            d.stream(start, until=start + speech_end + offset)
            on.send(dict(action='discardPauses', requestId=d.id))
            on.release(d.id)
            asked = time.perf_counter()
            on.send(dict(action='ping'))
            at, _ = on.until('online', timeout=10)
            answers.append(at - asked)
            time.sleep(0.15)
        failed = [l for l in on.errors[log:] if 'tail pass' in l or 'not in the speech engine' in l]
        a, b = both(paused)
        check('cancel race', max(answers) < 0.5 and not failed and a['text'] == b['text'] and a['tail'].get('stopCleanupCalls') == 0,
              f"6 cancels 0.18-0.30 s into the silence: the worker answered within {max(answers) * 1000:.0f} ms each, no failed pass; "
              f"the next dictation was prepared")

        # Restarted worker: no language route for the recording, so no tail pass; the route arrives, tail passes run.
        a, b = both(paused, route=False)
        late = {}
        for name, w in workers.items():
            d = Dictation(w, args, paused, route=False)
            start = time.perf_counter() + 0.05
            d.stream(start, until=start + 0.5)
            w.send(dict(action='prepareSpeech', requestId=d.id, language='en'))
            w.send(dict(d.prepared, action='prepareTail', samples=0))
            d.stream(start)
            late[name] = d.finish()
        check('restarted', a['text'] == b['text'] and a['tail'].get('passes') == 0 and a['tail'].get('stopCleanupCalls', 0) >= 1
              and late['on']['text'] == late['off']['text'] and late['on']['tail'].get('passes', 0) >= 1
              and late['on']['tail'].get('stopCleanupCalls') == 0,
              f"without a route: same text, tail passes {a['tail'].get('passes')}; once prepareSpeech came again: "
              f"tail passes {late['on']['tail'].get('passes')}, stop cleanup calls {late['on']['tail'].get('stopCleanupCalls')}")

        waits, texts = [], set()
        reference = run(off, args, paused, cut=speech_end + 0.45)['text']
        for offset in (0.20, 0.24, 0.28, 0.32, 0.36, 0.40, 0.45):
            a = run(on, args, paused, cut=speech_end + offset)
            b = run(off, args, paused, cut=speech_end + offset)
            waits.append(a['waited']); texts.add(a['text'] == b['text'])
        check('in flight', texts == {True} and max(waits) < 0.25 and reference != '',
              f"7 stops 0.20-0.45 s into the silence: same text each; waited for a running pass at most {max(waits) * 1000:.0f} ms")

        # Two recordings at once (caller sessions): the second starts in the first one's silence.
        results = {}
        for name, w in workers.items():
            one, two = Dictation(w, args, paused), Dictation(w, args, resumed)
            start = time.perf_counter() + 0.05
            one.stream(start)
            later = time.perf_counter()
            first_result = one.finish()
            two.stream(later)
            results[name] = (first_result, two.finish())
        check('sessions', all(results['on'][i]['text'] == results['off'][i]['text'] and results['on'][i]['text'] for i in (0, 1)),
              f"both recordings: same text; stop cleanup calls {[r['tail'].get('stopCleanupCalls') for r in results['on']]}")
    finally:
        for w in workers.values(): w.kill()
        fcntl.flock(lock, fcntl.LOCK_UN)
    for case, verdict, detail in rows: print(f'{case:10} {verdict:6} {detail}')
    print('tail_prep_check:', 'FAILED ' + ', '.join(failures) if failures else f'{len(rows)}/{len(rows)} passed')
    sys.exit(1 if failures else 0)


if __name__ == '__main__':
    main()
