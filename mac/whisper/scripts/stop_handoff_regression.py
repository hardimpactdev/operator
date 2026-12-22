#!/usr/bin/env python3
"""Real-Cohere pause/stop error, cancellation and unload checks.

Instrument only a DISPOSABLE copy of the final worker source, then build/sign its
helper in a copied app bundle. Instrumentation adds observations without changing
handoff decisions. --disable-buffer is the expected-failure negative control.
run uses cached model weights, an isolated data directory and synthetic 16 kHz PCM.
It requires positive buffer retention, release and next-recording recovery.
No shipping test flag, live microphone, model download or installed app mutation.
"""
import json,os,queue,signal,struct,subprocess,threading,time,wave,uuid,re,sys
from pathlib import Path

def instrument(package, disabled=False):
 p=package/'Sources/OperatorWhisper/Worker.swift';s=p.read_text()
 anchor='            refreshWiredBudget()\n        }\n        try handleRequest(request)'
 assert s.count(anchor)==1
 log='            refreshWiredBudget()\n            if action == "preparePause" || action == "transcribe" || release {\n                let fields: [String: Any] = ["kind": "bufferHandoff", "action": action ?? "", "requestId": id,\n                    "completed": completed, "kept": keep, "released": release,\n                    "cacheBefore": cached, "cacheAfter": Memory.cacheMemory]\n                if let data = try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys) {\n                    try? FileHandle.standardError.write(contentsOf: data + Data([10]))\n                }\n            }\n        }\n        try handleRequest(request)'
 s=s.replace(anchor,log)
 if disabled:
  anchor='let keep = completed && action == "preparePause"'
  assert s.count(anchor)==1
  s=s.replace(anchor,'let keep = false && completed && action == "preparePause"')
 p.write_text(s)

if len(sys.argv)>1 and sys.argv[1]=='instrument':
 instrument(Path(sys.argv[2]),'--disable-buffer' in sys.argv);sys.exit(0)
if len(sys.argv)!=6 or sys.argv[1]!='run':
 raise SystemExit('usage: stop_handoff_regression.py instrument DISPOSABLE_PACKAGE [--disable-buffer] | run APP MODELS WAV OUTPUT')
app=Path(sys.argv[2]).resolve();models=Path(sys.argv[3]).resolve();clip=Path(sys.argv[4]).resolve();P=Path(sys.argv[5]).resolve();P.mkdir(parents=True,exist_ok=False)
binary=app/'Contents/Helpers/OperatorSTT.app/Contents/MacOS/operator-stt'
data=P/'data';data.mkdir();(data/'models').symlink_to(models)
env={k:v for k,v in os.environ.items() if not k.startswith('OPERATOR_')}
env.update(OPERATOR_SPEECH_RESOURCES=str(app/'Contents/Resources/speech'),OPERATOR_MODEL_BASE_URL='http://127.0.0.1:9',HF_ENDPOINT='http://127.0.0.1:9')
q=queue.Queue();events=[];errors=[];mon=[];fail=[];done=threading.Event();started=time.monotonic();cases=[]
rfd,wfd=os.pipe()
p=subprocess.Popen([str(binary),str(data)],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,bufsize=1,env=env,pass_fds=(rfd,),preexec_fn=lambda:os.dup2(rfd,3),start_new_session=True)
os.close(rfd)
def output():
 for line in p.stdout:
  try:d=json.loads(line)
  except Exception:d={'type':'invalid','line':line}
  events.append(d);q.put(d)
 q.put({'type':'EOF'})
def stderr():
 for line in p.stderr:errors.append(line)
def guard():
 while not done.is_set():
  pressure=int(subprocess.check_output(['sysctl','-n','kern.memorystatus_vm_pressure_level'],text=True));swap=subprocess.check_output(['sysctl','-n','vm.swapusage'],text=True);v=subprocess.run(['ps','-p',str(p.pid),'-o','rss='],capture_output=True,text=True).stdout.strip()
  s=dict(pressure=pressure,swapMiB=float(re.search(r'used = ([\d.]+)M',swap).group(1)),rssKiB=int(v or 0),elapsed=time.monotonic()-started);mon.append(s)
  if pressure!=1 or s['swapMiB']>64 or s['rssKiB']>6*1024**2 or s['elapsed']>120:
   fail.append(s)
   if p.poll() is None:os.killpg(p.pid,signal.SIGTERM)
   return
  done.wait(.5)
for f in [output,stderr,guard]:threading.Thread(target=f,daemon=True).start()
def send(x):p.stdin.write((json.dumps(x) if not isinstance(x,str) else x)+'\n');p.stdin.flush()
def until(kind,rid=None):
 while True:
  d=q.get(timeout=30)
  assert d['type'] not in ['EOF','invalid'],d
  if d['type']==kind and (rid is None or d.get('requestId')==rid):return d
  if d['type']=='error' and kind!='error':raise AssertionError(d)
def load():
 send(dict(action='load',model='cohere-transcribe',detector='none',voiceCommands=False));return until('loaded')
def stream(rid,pcm):
 name=rid.encode()
 for off in range(0,len(pcm),16000):
  b=pcm[off:off+16000];packet=memoryview(bytes([1,len(name)])+name+struct.pack('<II',off//2,len(b)//2)+b)
  while packet:packet=packet[os.write(wfd,packet):]
def markers():
 return [json.loads(x[x.index('{'):]) for x in errors if '"kind":"bufferHandoff"' in x]
try:
 until('online');load()
 with wave.open(str(clip)) as w:assert (w.getframerate(),w.getsampwidth(),w.getnchannels())==(16000,2,1);pcm=w.readframes(w.getnframes())
 for case in ['malformed','discard','bad-stop','unload']:
  rid=case+'-'+uuid.uuid4().hex[:8];stream(rid,pcm)
  base=dict(model='cohere-transcribe',language='en',dictionary=[],context='',postProcessing='none',cleanupEnabled=False,requestId=rid,pauseTranscription=True)
  send(dict(base,action='preparePause',cutSample=len(pcm)//2,endSeconds=len(pcm)/32000,sentenceCut=True))
  # Controlled overlap with the actual decode. A positive retained-cache marker is required;
  # failure to reach it fails the test rather than counting an unexercised branch as passing.
  time.sleep(.01)
  if case=='malformed':
   send('not json')
   send(dict(action='ping',requestId=rid+'-malformed-fence'))
  if case=='discard':send(dict(action='discardPauses',requestId=rid))
  if case=='unload':send(dict(action='unload'))
  stop=dict(base,action='transcribe',samples=len(pcm)//2)
  if case=='bad-stop':stop['model']='invalid-model'
  send(stop)
  until('pauseReady',rid)
  if case=='malformed':
   until('error');until('online')
  if case=='unload':until('unloaded')
  result=until('error' if case in ['bad-stop','unload'] else 'result',rid)
  # Ping is a serial fence after the handler's defer and error path.
  send(dict(action='ping'));until('online')
  own=[x for x in markers() if x['requestId']==rid or (case=='unload' and x['action']=='unload')]
  kept=[x for x in own if x['action']=='preparePause' and x['kept'] and x['cacheAfter']>0]
  assert len(kept)==1,(case,'handoff not exercised',own)
  final=[x for x in own if x['action']=='transcribe'];assert len(final)==1 and final[0]['released'] and final[0]['cacheAfter']<=final[0]['cacheBefore'],(case,own)
  if case=='malformed':assert not any(x['requestId']==rid+'-malformed-fence' for x in markers()),(case,'malformed request left retained buffers for ping to clear',markers())
  if case in ['discard','unload']:
   released=[x for x in own if x['action']==('discardPauses' if case=='discard' else 'unload')]
   assert released and released[-1]['released'] and released[-1]['cacheAfter']<=released[-1]['cacheBefore'],(case,own)
  if case in ['bad-stop','unload']:assert final[0]['completed'] is False,(case,own)
  cases.append(dict(case=case,requestId=rid,markers=own,result=result))
  if case=='unload':load()
  recovery=case+'-recovery';send(dict(action='transcribe',model='cohere-transcribe',language='en',path=str(clip),cleanupEnabled=False,postProcessing='none',requestId=recovery));answer=until('result',recovery);assert answer.get('text'),answer
  cases[-1]['recovery']=answer
  print(case,'PASS positive retained-cache/error/recovery checks',flush=True)
finally:
 if p.poll() is None:
  p.stdin.close()
  try:p.wait(timeout=10)
  except subprocess.TimeoutExpired:os.killpg(p.pid,signal.SIGTERM);p.wait(timeout=5)
 os.close(wfd);done.set()
 (P/'stderr.log').write_text(''.join(errors))
 (P/'results.json').write_text(json.dumps(dict(cases=cases,events=events,monitor=mon,failure=fail,returncode=p.returncode),indent=2))
assert not fail and p.returncode==0 and len(cases)==4
