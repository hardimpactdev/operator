#!/usr/bin/env python3
"""Test-only instrumentation of a disposable worker source copy; never a shipping flag.

instrument SOURCE copies no files: caller supplies a disposable package copy.
off|cache BINARY DATA RESOURCES WAV runs real Worker request dispatch and cleanup with
deterministic speech and injected failures. Requires Qwen's cached weights.

In mac/, copy whisper/{Package.swift,Sources} into an ignored build/test-package,
link its .deps to whisper/.deps, then run this script's instrument command there.
Build that package with swift build --package-path build/test-package --scratch-path
build/test-compile -c release --build-system native --product operator-stt.
Place the matching mlx.metallib beside the test binary. Run off and cache separately.
Use scripts/test-whisper.sh for the existing model-free worker and golden checks.
"""
import json, os, queue, subprocess, sys, threading
from pathlib import Path

def replace(s,old,new):
    assert s.count(old)==1, (old,s.count(old))
    return s.replace(old,new)

def instrument(root):
    p=root/'Sources/OperatorWhisper/Worker.swift'; s=p.read_text()
    s=replace(s,'    private var preparedFor: String?', '''    private var testFault = ""
    private var testRaw = "Um, hello."
    private var preparedFor: String?''')
    s=replace(s,'        case "ping":','''        case "testConfigure":
            testFault = request["fault"] as? String ?? ""
            testRaw = request["raw"] as? String ?? "Um, hello."
            selected = Worker.cohereKey
            out.emit("testConfigured")
            return
        case "testState":
            out.emit("testState", ["reference": cleaner?.testReference ?? "",
                "cache": cleaner?.testCache ?? [], "preparedFor": preparedFor ?? "",
                "edits": edits != nil, "layout": layout != nil])
            return
        case "ping":''')
    s=replace(s,'        guard selected != nil else { throw WorkerError("Load the selected model before transcribing.") }','''        var testRules = try textResources().1
        if !cleanup { testRules.enabled = false }
        return Decoded(text: Cleanup.cleanTranscript(testRaw, language: language, rules: testRules), duration: 2,
            vocabulary: [], info: ContextInfo(tokens: 0, promptTokens: 0, reason: "fixture"), language: language)
        guard selected != nil else { throw WorkerError("Load the selected model before transcribing.") }''')
    s=replace(s,'                let (sentences, before, stats) = try window.finish(','''                if testFault == "window" { throw WorkerError("injected live-window failure") }
                let (sentences, before, stats) = try window.finish(''')
    s=replace(s,'            out.emit("pauseReady", ["requestId": request["requestId"] ?? NSNull(), "preparedSeconds": Double(window.start) / 16000,','''            out.emit("pauseReady", ["requestId": request["requestId"] ?? NSNull(), "preparedSeconds": Double(window.start) / 16000,''')
    # Throw after actual prefill: the catch must clear arrays that were already installed.
    s=replace(s,'                try withError { try prepareCleanup(request) }','''                try withError {
                    try prepareCleanup(request)
                    if testFault == "prefill" { throw WorkerError("injected post-prefill failure") }
                }''')
    s=replace(s,'            outcome.diagnostic?.request = request["requestId"] as? String ?? ""','''            if testFault == "cleanup" { throw WorkerError("injected post-generation failure") }
            outcome.diagnostic?.request = request["requestId"] as? String ?? ""''')
    p.write_text(s)
    p=root/'Sources/OperatorWhisper/LM/Cleaner.swift'; s='import CryptoKit\n'+p.read_text()
    # Numerical fingerprint of readable prefix positions and recurrent state. Spare capacity
    # past KVCache.offset is shared scratch space and is never attention context.
    s=replace(s,'    private var dictation: (reference: String, cache: [LayerCache])?', '''    var testReference: String { dictation?.reference ?? "" }
    var testCache: [String] {
        (dictation?.cache ?? []).flatMap { layer -> [MLXArray] in
            switch layer {
            case .attention(let c): return [c.keys, c.values].compactMap { $0?[.ellipsis, ..<c.offset, 0...] }
            case .linear(let c): return [c.conv, c.state].compactMap { $0 }
            }
        }.map { array in
            eval(array)
            let values = array.asType(.float32).asArray(Float.self)
            let data = values.withUnsafeBytes { Data($0) }
            return "\\(array.shape):" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }
    private var dictation: (reference: String, cache: [LayerCache])?''')
    p.write_text(s)

class Worker:
    def __init__(self,binary,data,res):
        env={k:v for k,v in os.environ.items() if not k.startswith('OPERATOR_')}
        env.update(OPERATOR_SPEECH_RESOURCES=res,OPERATOR_WARM_AFTER='off')
        self.p=subprocess.Popen([binary,data],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env=env)
        self.q=queue.Queue(); self.err=[]; self.count=0
        threading.Thread(target=lambda:[self.q.put(json.loads(x)) for x in self.p.stdout],daemon=True).start()
        threading.Thread(target=lambda:[self.err.append(x) for x in self.p.stderr],daemon=True).start()
        assert self.q.get(timeout=30)['type']=='online'
        self.ask('testConfigure',wanted='testConfigured')
    def ask(self,action,wanted=None,**kw):
        self.p.stdin.write(json.dumps(dict(action=action,**kw))+'\n'); self.p.stdin.flush()
        if wanted is None: return
        while True:
            value=self.q.get(timeout=120)
            if value['type']==wanted: return value
            assert value['type']!='error',value
    def state(self): return self.ask('testState',wanted='testState')
    def check(self,condition,message):
        assert condition,message
        self.count+=1; print('PASS',message,flush=True)
    def configure(self,**kw): self.ask('testConfigure',wanted='testConfigured',**kw)
    def load(self,**kw):
        self.ask('loadCleanup',wanted='cleanupLoaded',model='qwen35-4b',rewrite=True,profanityFilter=True,**kw)
    def prepare(self,rid,**kw):
        req=dict(requestId=rid,language='en',postProcessing='qwen35-4b',dictionary=['Hauzer','Mealou'],context='')
        req.update(kw); result=self.ask('prepareCleanup',wanted='cleanupPrepared',**req); self.ask('ping',wanted='online'); return result
    def transcribe(self,rid,**kw):
        # Path WAV is only recording input. Deterministic speech above isolates call-site rules.
        req=dict(requestId=rid,model='cohere-transcribe',path=sys.argv[5],samples=0,language='en',cleanupEnabled=True,postProcessing='none',dictionary=[],termFix=False)
        req.update(kw)
        return self.ask('transcribe',wanted='result',**req)
    def close(self):
        self.p.stdin.close(); self.p.wait(timeout=10)
        print(''.join(self.err),file=sys.stderr)

def off(w):
    for fallback in [False,True]:
        w.configure(fault='window' if fallback else '')
        for enabled in [False,True]:
            result=w.transcribe('off-'+str(fallback)+'-'+str(enabled),cleanupEnabled=enabled,pauseTranscription=fallback)
            want='Hello.' if enabled else 'Um, hello.'
            w.check(result['text']==want,f'cleanup={enabled}, live-failure={fallback}: {result["text"]!r}')
    w.check(any('injected live-window failure' in s for s in w.err),'forced production live-window catch was reached')

def cache(w):
    w.load(); w.configure(raw='Send the updated deployment report to Sarah before five.')
    w.prepare('initial'); initial=w.state()
    w.check(bool(initial['reference']),'fixed-language prefill installed a complete reference')
    w.transcribe('initial',postProcessing='qwen35-4b',dictionary=['Hauzer','Mealou'])
    after=w.state()
    print('KV SNAPSHOTS',json.dumps({'before':initial,'after':after}),flush=True)
    w.check(after['cache']==initial['cache'],'readable KV prefix and recurrent state stayed bit-for-bit unchanged')
    w.check(after['reference']==initial['reference'],'successful recording retained exact prefix')
    w.check(not after['edits'] and not after['layout'] and not after['preparedFor'],'success released sentence/edit/layout ownership')
    w.configure(raw='Do not publish the build today.')
    w.prepare('different-sentence')
    result=w.transcribe('different-sentence',postProcessing='qwen35-4b',dictionary=['Hauzer','Mealou'])
    w.check(result['text']=='Do not publish the build today.','next recording contains only its own sentence')
    w.check(w.state()['cache']==initial['cache'],'different generated sentence did not change readable cached prefix')
    w.prepare('cancel',language='auto'); before=w.state()
    w.check(before['reference']==initial['reference'] and before['preparedFor']=='cancel','skipped Auto prewarm claims ownership without overwriting prefix')
    w.ask('discardPauses',requestId='cancel'); w.ask('ping',wanted='online')
    w.check(w.state()['reference']=='','cancel after skipped prewarm invalidated retained prefix')
    for rid,terms,context in [('next',['Hauzer','Mealou'],''),('content',['Hauzer','Qwen'],''),('order',['Qwen','Hauzer'],''),('screen',['Qwen','Hauzer'],'Kubernetes deployment cluster')]:
        previous=w.state()['reference']; prep=w.prepare(rid,dictionary=terms,context=context); current=w.state()
        w.check(prep['prefilled'] and bool(current['reference']) and current['reference']!=previous,rid+' changed complete reference (miss)')
        prep=w.prepare(rid+'-same',dictionary=terms,context=context)
        w.check(not prep['prefilled'] and w.state()['cache']==current['cache'],rid+' unchanged full reference (hit)')
    retained=w.state()['reference']
    w.ask('discardPauses',requestId='cancel'); w.ask('ping',wanted='online')
    w.check(w.state()['reference']==retained,'late cancellation cannot clear the next recording prefix')
    w.configure(fault='prefill'); w.prepare('prefill-fail',dictionary=['Changed'])
    w.check(w.state()['reference']=='','injected failure after real prefill invalidated arrays')
    w.configure(fault='cleanup',raw='Send the updated deployment report to Sarah before five.')
    w.prepare('cleanup-fail'); w.transcribe('cleanup-fail',postProcessing='qwen35-4b',dictionary=['Hauzer','Mealou'])
    w.check(w.state()['reference']=='','injected failure after real generation invalidated arrays')
    w.configure(); w.prepare('before-error')
    w.ask('transcribe',requestId='bad',model='missing',wanted='error')
    w.check(w.state()['reference']=='','transcription error invalidated retained prefix')
    w.prepare('before-mode')
    w.ask('loadCleanup',wanted='cleanupLoaded',model='qwen35-4b',rewrite=True,profanityFilter=False)
    w.check(w.state()['reference']=='','mode change rebuilt immutable cleaner and cleared prefix')
    prep=w.prepare('auto-without-profanity',language='auto')
    w.check(prep['prefilled'],'Auto without profanity still prepares its usable reference')
    w.prepare('before-off'); w.ask('unloadCleanup',wanted='cleanupUnloaded')
    w.check(w.state()['reference']=='','Off/unload released cleaner')
    w.load(); w.check(w.state()['reference']=='','On loaded a new cleaner without prior prefix')
    w.prepare('after-on'); w.transcribe('after-on',postProcessing='qwen35-4b',dictionary=['Hauzer','Mealou'])
    w.check(bool(w.state()['reference']),'next recording after On completed and retained new prefix')

if __name__=='__main__':
    if sys.argv[1]=='instrument': instrument(Path(sys.argv[2]))
    else:
        w=Worker(*sys.argv[2:5])
        try:
            (off if sys.argv[1]=='off' else cache)(w)
            print(f'Worker {sys.argv[1]}: {w.count} checks passed')
        finally: w.close()
