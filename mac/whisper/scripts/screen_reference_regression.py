#!/usr/bin/env python3
"""Real Qwen + Worker dispatch, with the existing disposable speech fixture.

Use this script with "instrument PACKAGE" on a disposable copy of the current package.
Build that copy as documented there. Run:
  python3 screen_reference_regression.py BINARY DATA RESOURCES UNUSED_WAV

No speech weights or microphone are used: testConfigure supplies the transcript.
Qwen, its prefill/cache and the Worker prepare/Stop/report paths are real.
"""
import json
import sys
from pathlib import Path
from worker_regression import Worker, instrument as instrument_worker, replace

def instrument(root):
    instrument_worker(root)
    p = root / 'Sources/OperatorWhisper/LM/Cleaner.swift'
    s = replace(p.read_text(), '    private func base(_ reference: String) -> [LayerCache] {',
                '    var testReferenceBuilds = 0\n    private func base(_ reference: String) -> [LayerCache] {')
    s = replace(s, '        prefill(tokenizer.encode(reference), into: cache)',
                '        testReferenceBuilds += 1\n        prefill(tokenizer.encode(reference), into: cache)')
    p.write_text(s)
    p = root / 'Sources/OperatorWhisper/Worker.swift'
    s = replace(p.read_text(), '"cache": cleaner?.testCache ?? [],',
                '"cache": cleaner?.testCache ?? [], "referenceBuilds": cleaner?.testReferenceBuilds ?? 0,')
    p.write_text(s)

def check(w):
    dictionary = [f'Dictionary{i}' for i in range(1, 114)]
    context = 'So, please prioritize getting that CPU of Swamp serve under control.'
    w.ask('loadCleanup', wanted='cleanupLoaded', model='qwen35-4b', rewrite=True, profanityFilter=False)
    w.configure(raw='prioritize the CPU of swamp surf')
    req = dict(dictionary=dictionary, context=context)
    prep = w.prepare('screen', **req)
    initial = w.state()
    w.check(prep['prefilled'], 'screen Reference prefilled while recording')
    w.check('Swamp serve' in initial['reference'], '113 Dictionary words leave room for Swamp serve')
    w.check('Dictionary60' in initial['reference'], 'all 60 existing Dictionary slots preserved')
    same = w.prepare('screen', **req)
    w.check(not same['prefilled'], 'same request reuses prefill')
    result = w.transcribe('screen', postProcessing='qwen35-4b', **req)
    after = w.state()
    w.check(after['reference'] == initial['reference'], 'Stop used the exact prepared Reference')
    w.check(after['referenceBuilds'] == initial['referenceBuilds'], 'Stop made no additional Reference prefill')
    w.check(after['cache'] == initial['cache'], 'Stop left prepared KV/recurrent state unchanged')
    report = result['screenContext']
    w.check(report['prompt'] == initial['reference'], 'Settings reports the exact Qwen Reference')
    w.check('Swamp serve' in report['text'], 'Words chosen contains the actual screen phrase')
    w.check('Dictionary' not in report['text'], 'Words chosen shows screen terms only')
    print('RESULT', json.dumps(result), flush=True)
    # Repeating it after success can reuse the same complete prefix across recordings.
    w.check(not w.prepare('next', **req)['prefilled'], 'next dictation reuses the exact Reference')
    w.check(not w.prepare('auto', language='auto', **req)['prefilled'],
            'Auto and English keep this English/Dutch screen selection identical')
    w.ask('discardPauses', requestId='auto')
    w.ask('ping', wanted='online')
    w.check(not w.state()['reference'], 'Cancel clears the owned prefix')
    dense = 'Swamp serve\n' + '\n'.join(f'Module{i} and garden chair forest river cloud' for i in range(1, 100))
    dense_req = dict(dictionary=dictionary, context=dense)
    w.prepare('dense', **dense_req)
    dense_before = w.state()
    dense_result = w.transcribe('dense', postProcessing='qwen35-4b', **dense_req)
    w.check(w.state()['referenceBuilds'] == dense_before['referenceBuilds'],
            'full-budget Stop also makes no additional Reference prefill')
    dense_report = dense_result['screenContext']
    w.check(96 < dense_report['tokens'] <= 320, 'dense screen uses the independent Qwen token budget')
    w.check('Swamp serve' in dense_report['text'], 'dense screen retains the nearest common-word phrase')
    print('DENSE', json.dumps(dense_result), flush=True)
    # Cleanup off must not claim that captured words reached Qwen.
    off = w.transcribe('off', postProcessing='none', **req)
    w.check(off['screenContext']['text'] == '' and off['screenContext']['tokens'] == 0,
            'cleanup off reports no chosen screen words')
    w.ask('loadCleanup', wanted='cleanupLoaded', model='qwen35-4b', rewrite=False, profanityFilter=False)
    decisions = w.transcribe('decisions', postProcessing='qwen35-4b', **req)
    w.check(decisions['screenContext']['text'] == ''
            and decisions['screenContext']['reason'] == 'rewrite_disabled',
            'Dictionary-only mode reports no Qwen screen reference')
    print(f'Screen reference Worker: {w.count} checks passed', flush=True)

if __name__ == '__main__':
    if sys.argv[1] == 'instrument':
        instrument(Path(sys.argv[2]))
        sys.exit(0)
    # Worker.transcribe's fixture WAV argument is argv[5].
    args = sys.argv[1:]
    sys.argv = [sys.argv[0], 'screen', *args]
    w = Worker(*args[:3])
    try:
        check(w)
    finally:
        w.close()
