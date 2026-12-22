#!/usr/bin/env python3
"""Disposable Worker integration fixture. No models, recordings or test flags in shipping code.

prepare BUILD_PACKAGE copies this worktree's worker sources and injects deterministic model
boundaries there. Build it using --scratch-path in this checkout, then check BINARY OUTPUT.
This exercises production request dispatch, live/whole/fallback assembly and PostProcessor,
including actual review event propagation. It does not test model accuracy or physical capture.
"""
import hashlib, json, os, queue, shutil, sqlite3, subprocess, sys, threading, wave
from pathlib import Path

MAC = Path(__file__).resolve().parents[2]

def replace(source, old, new):
    assert source.count(old) == 1, (old, source.count(old))
    return source.replace(old, new)

def prepare(target):
    target = target.resolve()
    assert target.is_relative_to(MAC / 'build'), 'Only an ignored disposable package in this checkout is allowed'
    target.mkdir(parents=True, exist_ok=False)
    shutil.copy(MAC / 'whisper/Package.swift', target)
    shutil.copytree(MAC / 'whisper/Sources', target / 'Sources')
    (target / '.deps').symlink_to(MAC / 'whisper/.deps', target_is_directory=True)
    path = target / 'Sources/OperatorWhisper/Worker.swift'
    s = path.read_text()
    s = replace(s, '    private var preparedFor: String?', '''    private var fixtureRaw = "Um, use three terabytes."
    private var fixtureWindowFailure = false
    private var preparedFor: String?''')
    s = replace(s, '        case "ping":', '''        case "reviewFixture":
            selected = Worker.cohereKey
            fixtureRaw = request["raw"] as? String ?? "Um, use three terabytes."
            fixtureWindowFailure = request["failWindow"] as? Bool == true
            _ = Cleaner.useRewrite(true)
            if let id = request["requestId"] as? String {
                sessions.receive(kind: 1, id: id, offset: 0, samples: [Int16](repeating: 1000, count: 160000))
            }
            out.emit("fixtureReady")
            return
        case "ping":''')
    s = replace(s, '        let speech: Bool? = SpeechActivity.hasSpeech(audio) ? (try? speechPresence.hasSpeech(audio)) : false',
                '        let speech: Bool? = true // synthetic fixture bypasses only acoustic gating')
    s = replace(s, '            decoded = try withError { try localCohere().transcribe(audio, language: chosen) }.text',
                '            decoded = fixtureRaw // deterministic model boundary, real trace and rules below')
    a = s.index('        // Decisions or the rewrite on the Operator server', s.index('    private func cleanupModel('))
    b = s.index('\n    }', a)
    s = s[:a] + '        return ReviewFixtureModel()\n' + s[b:]
    s = replace(s, '                let (sentences, before, stats) = try window.finish(',
                '                if fixtureWindowFailure { throw WorkerError("injected live-window failure") }\n                let (sentences, before, stats) = try window.finish(')
    # The actual headless coordinator sends ordinary model-load/prewarm requests. Replace
    # those boundaries only in this disposable package; no downloads or real inference.
    s = replace(s, '            try load(request["model"], detector: request["detector"], voiceCommands: request["voiceCommands"] as? Bool ?? true)',
                '            selected = Worker.cohereKey; languageDetector = LanguageDetection.selected(request["detector"]); voiceCommands = request["voiceCommands"] as? Bool ?? true // fixture load')
    s = replace(s, '            try loadCleanup(request["model"])',
                '            out.emit("cleanupLoaded", ["model": request["model"] ?? "qwen35-4b", "requestId": request["requestId"] ?? ""])')
    s = replace(s, '            server.nudge()\n            warmUp(language: request["language"] as? String ?? "auto")\n            try prepareSpeech(request)',
                '            // fixture prewarm is a no-op')
    s = replace(s, '                try withError { try prepareCleanup(request) }', '                _ = request // fixture prewarm')
    path.write_text(s)
    (target / 'Sources/OperatorWhisper/ReviewFixtureModel.swift').write_text('''import Foundation
final class ReviewFixtureModel: CleanupModel {
    func complete(_ text: String, reference: String, before: String, alternatives: [Alternative], deadline: TimeInterval) -> String? {
        let reply = text.replacingOccurrences(of: "use three", with: "Use three")
        ReviewTrace.record("qwenRewrite", ["model": "fixture-qwen", "revision": "fixture", "location": "fixture",
            "input": text, "output": reply, "reference": reference, "before": before])
        return reply
    }
}
''')


def check(binary, output):
    output.mkdir(parents=True, exist_ok=True)
    env = {k:v for k,v in os.environ.items() if not k.startswith('OPERATOR_')}
    env.update(OPERATOR_SPEECH_RESOURCES=str(MAC/'whisper/Resources'), OPERATOR_WARM_AFTER='off', OPERATOR_LOCATE_END='off')
    process = subprocess.Popen([str(binary), str(output/'data')], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=(output/'stderr.log').open('w'), text=True, env=env)
    messages = queue.Queue()
    threading.Thread(target=lambda: [messages.put(json.loads(line)) for line in process.stdout], daemon=True).start()
    events = []
    def send(action, wanted, **kw):
        process.stdin.write(json.dumps(dict(action=action, **kw))+'\n'); process.stdin.flush()
        while True:
            event = messages.get(timeout=40); events.append(event)
            assert event['type'] != 'error', event
            if event['type'] == wanted: return event
    try:
        assert messages.get(timeout=30)['type'] == 'online'
        for path in ['whole', 'live', 'fallback', 'off']:
            rid = 'review-'+path
            start = len(events)
            send('reviewFixture', 'fixtureReady', requestId=rid, failWindow=path=='fallback')
            request = dict(requestId=rid, model='cohere-transcribe', samples=160000, language='en', cleanupEnabled=path!='off',
                           postProcessing='qwen35-4b' if path!='off' else 'none', dictionary=['Nick'], context='fixture screen',
                           pauseTranscription=path in ['live','fallback'])
            if path == 'live':
                send('preparePause', 'pauseReady', **request, cutSample=96000, endSeconds=6)
            result = send('transcribe', 'result', **request)
            assert result['workerStopSeconds'] >= 0 and result['seconds'] >= 0, result
            assert result['workerStopSeconds'] + 0.01 >= result['seconds'], result
            stages = [e['evidence'] for e in events[start:] if e['type']=='reviewStage']
            raw = [e for e in stages if e['stage']=='recognition' and e['status']=='completed']
            assert raw and all(e['output']=='Um, use three terabytes.' for e in raw), raw
            assert all(e['requestId']==rid for e in events[start:] if e['type']=='reviewStage')
            assert any(e['stage']=='speechRules' for e in stages)
            assert any(e['stage']=='request' and e['context']=='fixture screen' for e in stages)
            if path != 'off':
                calls = [e for e in stages if e['stage']=='qwenRewrite']
                assert calls and all('Um,' not in e['input'] for e in calls), calls
                assert all('3 TB' not in e['output'] for e in calls)
                assert result['text']=='Use three terabytes.', result
            else:
                assert result['text']=='Um, use three terabytes.', result
                assert any(e['stage']=='cleanup' and e['status']=='skipped' for e in stages)
            if path == 'fallback': assert any(e['stage']=='liveFallback' for e in stages)
            assert 'raw Cohere' not in result['recognitionSource']
            print('PASS production Worker '+path+': raw recognition, actual cleanup input/output, rules, settings and session identity')
        (output/'events.json').write_text(json.dumps(events, indent=2))
    finally:
        process.stdin.close()
        try: process.wait(timeout=10)
        except subprocess.TimeoutExpired: process.terminate(); process.wait(timeout=5)

def check_archive(data, source):
    """Inspect the persisted corpus after headless exits, reopening both SQLite and WAV."""
    root = data / 'state/transcription-archive'
    with sqlite3.connect(f'file:{root / "archive.sqlite"}?mode=ro', uri=True) as db:
        runs = [json.loads(row[0]) for row in db.execute('SELECT json FROM runs')]
        assert len(runs) == 1, runs
        run = runs[0]
        stages = [json.loads(row[0])['fields'] for row in db.execute('SELECT json FROM stages WHERE run=? ORDER BY sequence', (run['id'],))]
        assert run['sessionID'] == run['id']
        assert run['text'] == 'Use 3 TB.' and run['workerFinal'] == 'Use three terabytes.'
        assert any(e['stage']=='recognition' and e['output']=='Um, use three terabytes.' for e in stages)
        assert any(e['stage']=='qwenRewrite' and e['output']=='Use three terabytes.' for e in stages)
        assert any(e['stage']=='unitSymbols' and e['output']=='Use 3 TB.' for e in stages)
        assert db.execute('SELECT count(*) FROM pending').fetchone()[0] == 0
        recording = root / hashlib.sha256(run['id'].encode()).hexdigest() / 'audio.wav'
        with wave.open(str(recording)) as wav:
            assert wav.getframerate()==16000 and wav.getnchannels()==1 and wav.getsampwidth()==2
            assert wav.getnframes()==run['sampleCount']
            actual = wav.readframes(wav.getnframes())
        with wave.open(str(source)) as wav: original = wav.readframes(wav.getnframes())
        assert actual[:len(original)] == original, 'original PCM changed'
        assert not any(actual[len(original):]), 'tail must be capture silence'
        assert recording.stat().st_mode & 0o777 == 0o600
        print('PASS real native helper + coordinator + fixture Worker: exact original PCM, full stopped sample count, separate speech/Qwen/unit stages, stable run ID, persisted restart-readable archive')

if __name__ == '__main__':
    if sys.argv[1]=='prepare': prepare(Path(sys.argv[2]))
    elif sys.argv[1]=='archive': check_archive(Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve())
    else: check(Path(sys.argv[2]).resolve(), Path(sys.argv[3]).resolve())
