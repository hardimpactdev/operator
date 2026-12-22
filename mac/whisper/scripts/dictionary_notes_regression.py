#!/usr/bin/env python3
"""Real Qwen + Worker dispatch for Dictionary notes and sounds-like variants (docs/dictionary-notes.md).

Synthetic Dictionary only; never the maintainer's. Instrument and build a disposable package copy as
worker_regression.py documents, then run:
  python3 dictionary_notes_regression.py BINARY DATA RESOURCES UNUSED_WAV [RUNS]

For each cleanup mode (Sentence rewrite, decisions) every case runs with and without the
details: the text, and the median cleanup seconds over RUNS (default 7) for the timing table.
"""
import json
import statistics
import sys
from pathlib import Path
from worker_regression import Worker, instrument

DICTIONARY = ['Conn', 'Mealou', 'Qwen', 'Hauzer']
DETAILS = {'Conn': {'note': 'our agent development environment, e.g. "Merge it in main for Conn."',
                    'soundsLike': ['con', 'kahn']}}
# (transcript, word that must appear or None, word that must not appear or None)
CASES = [
    ('could you make sure it gets merged in the main branch for con', 'Conn', None),
    ('pros and cons of this approach', None, 'Conn'),
    ('the con artist took his money', None, 'Conn'),
    ('open kahn and start a thread', 'Conn', None),
    ('open the milu repo', 'Mealou', None),
    ('push it to con and run the tests', 'Conn', None),
    ('honestly the whole thing was a con', None, 'Conn'),
    ('kahn called me yesterday about the invoice', None, 'Conn'),
]


def run(w, rid, raw, details):
    w.configure(raw=raw)
    req = dict(postProcessing='qwen35-4b', dictionary=DICTIONARY, termFix=True)
    if details:
        req['dictionaryDetails'] = DETAILS
    result = w.transcribe(rid, **req)
    return result['text'], (result.get('cleanup') or {}).get('seconds', 0.0), result.get('cleanup') or {}


def main():
    binary, data, resources = sys.argv[1:4]
    runs = int(sys.argv[5]) if len(sys.argv) > 5 else 7
    sys.argv = [sys.argv[0], 'notes', binary, data, resources, sys.argv[4]]
    w = Worker(binary, data, resources)
    failures = []
    table = []
    try:
        for rewrite in [True, False]:
            mode = 'rewrite' if rewrite else 'decisions'
            w.ask('loadCleanup', wanted='cleanupLoaded', model='qwen35-4b', rewrite=rewrite, profanityFilter=False)
            run(w, 'warm', 'warm up the model please', False)
            for i, (raw, want, unwanted) in enumerate(CASES):
                row = {'mode': mode, 'raw': raw}
                for details in [False, True]:
                    texts, seconds = [], []
                    for r in range(runs):
                        text, s, cleanup = run(w, f'{mode}-{i}-{details}-{r}', raw, details)
                        texts.append(text)
                        seconds.append(s)
                    key = 'with' if details else 'without'
                    row[key] = texts[0]
                    row[key + 'Stable'] = len(set(texts)) == 1
                    row[key + 'Ms'] = round(statistics.median(seconds) * 1000, 1)
                    if details:
                        row['decisions'] = cleanup.get('decisions')
                        ok = (want is None or want in texts[0]) and (unwanted is None or unwanted not in texts[0])
                        row['pass'] = ok
                        if not ok:
                            failures.append(f'{mode}: {raw!r} -> {texts[0]!r}')
                table.append(row)
                print('CASE', json.dumps(row), flush=True)
    finally:
        w.close()
    print('TABLE', json.dumps(table), flush=True)
    print(f'Dictionary notes: {sum(r["pass"] for r in table)}/{len(table)} cases passed', flush=True)
    for f in failures:
        print('FAIL', f, flush=True)
    sys.exit(1 if failures else 0)


if __name__ == '__main__':
    if sys.argv[1] == 'instrument':
        instrument(Path(sys.argv[2]))
        sys.exit(0)
    main()
