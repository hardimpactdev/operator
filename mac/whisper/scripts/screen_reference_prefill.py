#!/usr/bin/env python3
"""Seven warm worker prefill/reuse measurements per synthetic screen.

Run from the repo root:
  python3 mac/whisper/scripts/screen_reference_prefill.py BINARY DATA before|after OUTPUT_JSON

Uses the repository resources and cached Qwen weights in DATA. "before" supplies
the equivalent Dictionary-only Reference to the unmodified baseline (its 60 slots
were full); this excludes the baseline's tiny Whisper screen-selection CPU cost.
No microphone, speech weights, server or app is used.
"""
import json, subprocess, threading, queue, os, sys, statistics, time
from pathlib import Path
root=Path.cwd()
binary=Path(sys.argv[1]).resolve()
env=dict(os.environ,OPERATOR_SPEECH_RESOURCES=str(root/'mac/whisper/Resources'),OPERATOR_WARM_AFTER='off')
p=subprocess.Popen([str(binary),str(Path(sys.argv[2]).resolve())],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env=env)
q=queue.Queue()
errors=[]
threading.Thread(target=lambda:[q.put(json.loads(s)) for s in p.stdout],daemon=True).start()
threading.Thread(target=lambda:[errors.append(s) for s in p.stderr],daemon=True).start()
def ask(action,wanted,**kw):
 p.stdin.write(json.dumps(dict(action=action,**kw))+'\n');p.stdin.flush()
 while True:
  r=q.get(timeout=180)
  if r['type']==wanted:return r
  if r['type'] in ('error','cleanupError'):raise RuntimeError(r)
try:
 print(q.get(timeout=30),flush=True)
 print(ask('loadCleanup','cleanupLoaded',model='qwen35-4b',rewrite=True),flush=True)
 dictionary=['Dictionary'+str(i) for i in range(1,114)]
 contexts={'swamp':'So, please prioritize getting that CPU of Swamp serve under control.',
 'full':'Swamp serve\n'+'\n'.join('Module'+str(i)+' and garden chair forest river cloud' for i in range(1,100))}
 results={}
 for scene,context in contexts.items():
  cold=[];warm=[]
  for i in range(7):
   rid=scene+str(i)
   req=dict(requestId=rid,language='en',postProcessing='qwen35-4b',dictionary=dictionary,
            context='' if sys.argv[3]=='before' else context)
   first=ask('prepareCleanup','cleanupPrepared',**req)
   second=ask('prepareCleanup','cleanupPrepared',**req)
   assert first['prefilled'] and not second['prefilled'], (first,second)
   cold.append(first['seconds']);warm.append(second['seconds'])
   print(scene,i,first,second,flush=True)
   p.stdin.write(json.dumps(dict(action='discardPauses',requestId=rid))+'\n');p.stdin.flush()
  results[scene]={'prefill':cold,'reuse':warm,'medianPrefill':statistics.median(cold),'medianReuse':statistics.median(warm)}
 Path(sys.argv[4]).write_text(json.dumps(results,indent=2))
finally:
 p.stdin.close()
 try:p.wait(timeout=10)
 except subprocess.TimeoutExpired:p.terminate();p.wait(timeout=10)
 print(''.join(errors),file=sys.stderr)
