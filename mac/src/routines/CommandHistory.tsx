import { invoke, isTauri } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { useEffect, useState } from "react";
import { ClipboardList, Trash2 } from "lucide-react";
import { AppIcon } from "./AppIcon";
import { StepTimeline } from "./StepTimeline";
import { DiagnosticCards, Disclosure, outcomeStatus } from "./DiagnosticCards";
import { when } from "../transcripts";
import { readHistory, writeHistory, diagnostic, saveRun, invocationCounts, type CommandRun } from "./history";
import { saveVerifiedRoutine, correctRoutine, routines, type Routine } from "./store";
import type { TriggerAction } from "./triggers";
import type { Inventory } from "./plan";
import { Calibrate } from "./Calibrate";
import { calibrationRecorder } from "./calibration";
import { Chevron, CopyButton, StatusIcon, type Tone } from "../ui";

/** Past spoken commands, newest first. The menu-bar panel shows the same list. */
export function CommandHistory({ copy }: { copy: (text: string) => void }) {
  const [error,setError]=useState("");
  const [runs,setRuns]=useState(readHistory);
  const [saved,setSaved]=useState(routines);
  const [limit,setLimit]=useState(20);
  useEffect(()=>{
    const refresh=()=>setRuns(readHistory());
    const refreshRoutines=()=>setSaved(routines());
    const onStorage=(event:StorageEvent)=>{if(event.key === "operator.commandHistory.v1" || event.key === null)refresh();if(event.key === "operator.routines.v1" || event.key === null)refreshRoutines();};
    let disposed=false;let unlisten:(()=>void)|undefined;
    if(isTauri())void listen("routine-history",refresh).then(stop=>{if(disposed)stop();else unlisten=stop;});
    const failed=()=>setError("Command history could not be saved. Clear older commands to free space.");
    window.addEventListener("storage",onStorage);window.addEventListener("operator-command-history",refresh);window.addEventListener("operator-routines",refreshRoutines);window.addEventListener("operator-command-history-error",failed);
    return ()=>{disposed=true;unlisten?.();window.removeEventListener("storage",onStorage);window.removeEventListener("operator-command-history",refresh);window.removeEventListener("operator-routines",refreshRoutines);window.removeEventListener("operator-command-history-error",failed);};
  },[]);
  return <div aria-label="Command history">
    {error && <p className="notice" role="status">{error}</p>}
    {!runs.length && <p className="empty">No commands yet.<br/>Press <kbd>right ⌥</kbd> + <kbd>right ⌘</kbd> and say what to do.</p>}
    {runs.slice(0,limit).map(run=><RunCard key={run.id} run={run} routine={saved.find(item=>item.id===run.routineId)} copy={copy} notify={setError}/>)}
    {runs.length>limit && <div className="more"><button className="quiet" onClick={()=>setLimit(limit+20)}>Show {Math.min(20, runs.length-limit)} more</button></div>}
  </div>;
}

const statusText: Record<CommandRun["status"], string> = { completed: "Done", dictation: "No command matched", rejected: "No command matched", partial: "Stopped partway", failed: "Failed", cancelled: "Cancelled", running: "Running", planning: "Planning", preview: "Preview" };
const tones: Record<CommandRun["status"], Tone> = { completed: "success", dictation: "neutral", rejected: "neutral", partial: "failed", failed: "failed", cancelled: "cancelled", running: "running", planning: "running", preview: "neutral" };

function RunCard({run,routine,copy,notify}: {run:CommandRun;routine?:Routine;copy:(text:string)=>void;notify:(text:string)=>void}) {
  const [open,setOpen]=useState(false);
  const [fixing,setFixing]=useState(false);
  const unsuccessful=["failed","rejected","dictation","partial"].includes(run.status);
  return <details className={`card ${unsuccessful ? "unsuccessful" : ""}`} open={open} onToggle={event=>setOpen(event.currentTarget.open)}>
    <summary><StatusIcon tone={tones[run.status]} label={statusText[run.status]}/><span className="card-heading"><span className="card-title">{run.request}</span><span className="card-meta">{(run.context.appId || run.context.appName) && <AppIcon appId={run.context.appId} name={run.context.appName || run.context.appId || ""}/>}<span>{statusText[run.status]}{run.context.appName ? ` · in ${run.context.appName}` : ""} · {when(run.created)}{run.source!=="voice" ? ` · ${run.source}` : ""}</span></span></span><Chevron/></summary>
    {open && <div className="card-body">
      <div className="result"><p>{run.message}</p><CopyButton text={run.request} copy={copy} label="Copy command"/></div>
      {run.routineId && <p className="meta">Saved command: {routine?.title || run.routineId} · version {run.routineVersion}</p>}
      <StepTimeline run={run}/>
      <Disclosure title={`Details · ${run.milliseconds} ms · ${invocationCounts(run).inferenceAttempts} model attempts`} status={outcomeStatus(run.status)}>{()=> <DiagnosticCards run={run}/>}</Disclosure>
      <div className="button-row">
        {run.status === "completed" && run.plan && <button onClick={()=>{try{const saved=saveVerifiedRoutine(run);saveRun({...run,routineId:saved.id,routineVersion:saved.version});notify(`Saved “${saved.title}”`);}catch(error){notify(error instanceof Error ? error.message : String(error));}}}>Save command</button>}
        {calibrationRecorder() && !["running","planning","preview"].includes(run.status) && !fixing && <button onClick={()=>setFixing(true)}>Calibrate</button>}
        {!run.correction && <button onClick={()=>{if(run.routineId)correctRoutine(run.routineId);saveRun({...run,correction:"User marked interpretation incorrect"});}}>Mark wrong</button>}
        <span className="trailing"><button className="icon-button" aria-label="Copy diagnostic log" title="Copy diagnostic log" onClick={()=>copy(diagnostic(run))}><ClipboardList size={14}/></button><button className="icon-button" aria-label="Delete from history" title="Delete from history" onClick={()=>writeHistory(readHistory().filter(item=>item.id!==run.id))}><Trash2 size={14}/></button></span>
      </div>
      {fixing && <CalibrateFromRun notify={notify} close={()=>setFixing(false)}/>}
    </div>}
  </details>;
}

/** Calibrate from a command that missed: pick the room or app it meant and record ten takes. Main
 *  window only (the panel cannot record takes). No word mapping since 2026-10-11: commands
 *  reach a target by its name or by sound. */
function CalibrateFromRun({notify,close}: {notify:(text:string)=>void;close:()=>void}) {
  const [target,setTarget]=useState("");
  const [inventory,setInventory]=useState<Inventory>();
  const [failed,setFailed]=useState(false);
  const [calibrating,setCalibrating]=useState(false);
  useEffect(()=>{void invoke<Inventory>("routine_inventory").then(setInventory).catch(()=>setFailed(true));},[]);
  const rooms=[...(inventory?.rooms??[])].sort((a,b)=>a.name.localeCompare(b.name));
  const apps=[...(inventory?.apps??[])].sort((a,b)=>a.name.localeCompare(b.name));
  const [kind,value]=[target.slice(0,target.indexOf(":")),target.slice(target.indexOf(":")+1)];
  const action: TriggerAction = kind==="room" ? {kind:"room",room:value} : {kind:"app",appId:value};
  const targetName = kind==="room" ? rooms.find(r=>r.slug===value)?.name ?? value : apps.find(a=>a.id===value)?.name ?? value;
  if (calibrating && target) return <div className="fix-match"><Calibrate action={action} name={targetName} done={text=>{if(text)notify(text);close();}}/></div>;
  return <div className="fix-match">
    <label className="field">Meant<select aria-label="Target" value={target} onChange={e=>setTarget(e.target.value)}>
      <option value="">{inventory ? "Choose a room or app…" : failed ? "Rooms and apps are unavailable right now" : "Loading…"}</option>
      {rooms.length>0 && <optgroup label="Rooms">{rooms.map(r=><option key={r.slug} value={`room:${r.slug}`}>{r.name}</option>)}</optgroup>}
      <optgroup label="Apps">{apps.map(a=><option key={a.id} value={`app:${a.id}`}>{a.name}</option>)}</optgroup>
    </select></label>
    <div className="button-row"><button className="primary" disabled={!target} onClick={()=>setCalibrating(true)}>Calibrate</button><button onClick={close}>Cancel</button></div>
  </div>;
}
