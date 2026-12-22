import { controlTrial, onlinePlanner, withTrial } from "./skills";
import { useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { prepareRoutine } from "./prepare";
import { commandInventory } from "./native";
import { newRun, saveRun, type CommandRun } from "./history";
import { routines, editRoutine, forgetRoutine, correctRoutine, bindRoutine, promoteRoutine, type Routine, type Parameter } from "./store";
import { validatePlan, type Context, type Inventory, type Plan } from "./plan";
import { Trash2 } from "lucide-react";
import { Chevron, Disclosure } from "../ui";
export type RoutineTest = (run: CommandRun, inventory: Inventory, routine?: Routine) => Promise<void>;

/** Home → Saved: try a command, then manage saved ones. */
export function SavedCommands({busy, context, execute}: {busy: boolean; context: Context; execute: RoutineTest}) {
  const [items,setItems]=useState(routines());
  const [request,setRequest]=useState(""); const [preview,setPreview]=useState<CommandRun>(); const [inventory,setInventory]=useState<Inventory>();
  const [working,setWorking]=useState(false); const [message,setMessage]=useState("");
  const previewGeneration = useRef(0);
  const previewRun = useRef<CommandRun | undefined>(undefined);
  function cancelPreview() {
    previewGeneration.current++;
    if (previewRun.current) { previewRun.current.status="cancelled";previewRun.current.message="Preview cancelled; nothing ran";saveRun(previewRun.current);previewRun.current=undefined; }
    setWorking(false);setPreview(undefined);setMessage("Preview cancelled; nothing ran");
  }
  const [names,setNames]=useState<Map<string,string>>();
  useEffect(()=>{void invoke<Inventory>("routine_inventory").then(inv=>setNames(new Map(inv.apps.map(a=>[a.id,a.name])))).catch(()=>{});},[]);
  useEffect(()=>{const refresh=()=>setItems(routines()); window.addEventListener("operator-routines",refresh);window.addEventListener("storage",refresh);return ()=>{window.removeEventListener("operator-routines",refresh);window.removeEventListener("storage",refresh);};},[]);
  async function inspect() {
    const generation = ++previewGeneration.current;
    setWorking(true);setPreview(undefined);setMessage("Checking the command…");
    const started = performance.now();
    const run = newRun(crypto.randomUUID(),request,context,"preview");previewRun.current=run;
    try {
      const inv=await commandInventory(request);if (generation!==previewGeneration.current) return;setInventory(inv);
      const {plan}=await prepareRoutine(run,inv,onlinePlanner ? (text,context)=>invoke("plan_routine",{text,context,controlTrial}) : undefined,()=>generation!==previewGeneration.current);
      if (generation!==previewGeneration.current) {saveRun(run);return;}
      run.plan=plan;run.status=plan?"preview":"rejected";run.message=plan ? "Preview only; nothing ran" : "Operator can’t do this as one command";setPreview(run);setMessage(run.message);
    } catch(error) {if(generation!==previewGeneration.current){saveRun(run);return;}run.status="failed";run.message=String(error);setMessage(run.message);}
    previewRun.current=undefined;
    run.milliseconds = Math.round(performance.now()-started);saveRun(run);setWorking(false);
  }
  async function runPreview() {
    if (!preview?.plan || !inventory) return;
    setWorking(true);
    try {await execute({...preview,id:crypto.randomUUID(),created:new Date().toISOString(),source:"test",status:"planning",steps:[],planSourceRunId:preview.id,decisions:preview.decisions.map(d=>({...d,invocation:false}))},inventory,items.find(r=>r.id===preview.routineId));setMessage("Done. See the Commands tab for the result.");}
    catch(error){setMessage(String(error));}finally{setWorking(false);}
  }
  return <div aria-label="Saved commands">
    <div className="card try">
      <div className="block">
        <span className="row-text"><span className="row-title">Try a command</span><span className="row-detail">Preview the steps without running them. “This app” means {context.appName||context.appId||"the app used for your last command"}.</span></span>
        <form className="inline-form" onSubmit={e=>{e.preventDefault();void inspect();}}><input aria-label="Command to try" value={request} onChange={e=>{setRequest(e.target.value);setPreview(undefined);}} placeholder="Open T3 and open its browser"/><button type="submit" disabled={busy||working||!request.trim()}>Preview</button></form>
        {preview?.plan&&<StepList plan={preview.plan} apps={names}/>}
        {(message || preview?.plan) && <div className="inline-form"><span className="status-line" role="status" style={{flex:1}}>{message}</span>{working && previewRun.current ? <button className="quiet" onClick={cancelPreview}>Cancel</button> : preview?.plan && <button className="primary" disabled={busy||working} onClick={()=>void runPreview()}>Run</button>}</div>}
      </div>
    </div>
    <p className="note saved-note">Save a finished command from the Commands tab, then say its name to run it again.</p>
    {items.map(item=><SavedCommand key={`${item.id}:${item.version}:${item.successes}`} item={item} apps={names} busy={busy||working} context={context} execute={execute}/>) }
    {!items.length && <p className="empty">No saved commands yet.</p>}
  </div>;
}

const layoutNames: Record<string, string> = { left_half: "left half", right_half: "right half", top_half: "top half", bottom_half: "bottom half", top_left: "top left", top_right: "top right", bottom_left: "bottom left", bottom_right: "bottom right", maximize: "full screen" };
/** Plain-language steps, with app names from the inventory when it is available. */
function StepList({plan, apps}:{plan:Plan; apps?: Map<string, string>}) {
  const app = (target: {kind: string; appId?: string}) => target.kind === "app" ? apps?.get(target.appId!) ?? target.appId! : target.kind === "current" ? "this app" : "the same app";
  const describe = (s: Plan["steps"][number]) => {
    switch (s.action) {
      case "switch_room": return `Switch to room ${s.room}`;
      case "open_link": return `Open ${s.url}`;
      case "open_url": return `Open ${s.url}${s.browserId ? ` in ${apps?.get(s.browserId) ?? s.browserId}` : ""}`;
      case "activate_app": return `Open ${app(s.target)}`;
      case "position_window": return `Move ${app(s.target)}${s.layout ? ` to the ${layoutNames[s.layout] ?? s.layout}` : ""}${s.displayId ? ` on ${s.displayId === "other" ? "the other display" : "another display"}` : ""}`;
      case "ensure_control": return `Show the ${s.control === "terminal" ? "terminal" : "integrated browser"} in ${app(s.target)}`;
      case "ensure_skill": return `${s.skill === "sidebar" ? "Sidebar" : "Select tab"} ${s.desired} in ${app(s.target)}`;
      case "close_window": return `Close the window of ${app(s.target)}`;
      case "quit_app": return `Quit ${app(s.target)}`;
      case "kill_app": return `Force quit ${app(s.target)}`;
    }
  };
  return <ol className="step-list">{plan.steps.map((s,i)=><li key={i}>{describe(s)}</li>)}</ol>;
}

function SavedCommand({item,apps,busy,context,execute}:{item:Routine;apps?:Map<string,string>;busy:boolean;context:Context;execute:RoutineTest}) {
  const [title,setTitle]=useState(item.title); const [plan,setPlan]=useState(JSON.stringify(item.plan,null,2)); const [parameters,setParameters]=useState(JSON.stringify(item.parameters,null,2));
  const [values,setValues]=useState<Record<string,string>>({});const [message,setMessage]=useState(""); const [working,setWorking]=useState(false);
  function attempt(fn:()=>void, done="Saved") {try{fn();setMessage(done);}catch(error){setMessage(error instanceof Error ? error.message : String(error));}}
  async function test() {
    setWorking(true);try{const inventory=withTrial(await invoke<Inventory>("routine_inventory"));const bound=bindRoutine(item,values,inventory,context);
      const run=newRun(crypto.randomUUID(),item.title,context,"test");run.plan=bound;run.routineId=item.id;run.routineVersion=item.version;
      await execute(run,inventory,item);setMessage("Done. See the Commands tab for the result.");
    }catch(error){setMessage(error instanceof Error ? error.message : String(error));}finally{setWorking(false);}
  }
  const needsRun = item.corrected || item.needsVerification || item.successes === 0;
  const state = item.corrected ? "Marked wrong · edit and run to reuse" : needsRun ? "Needs one successful run" : `${item.mode === "deterministic" ? "Fixed steps" : "Verified"} · ${item.successes} run${item.successes === 1 ? "" : "s"}${item.failures ? ` · ${item.failures} failed` : ""}`;
  return <details className="card">
    <summary><span className="card-heading"><span className="card-title">{item.title}</span><span className="meta">{item.plan.steps.length} step{item.plan.steps.length === 1 ? "" : "s"} · {state}</span></span>
      <input type="checkbox" role="switch" aria-label={`Use “${item.title}”`} checked={item.enabled} disabled={busy||working||(!item.enabled && needsRun)} onChange={e=>attempt(()=>editRoutine(item.id,{enabled:e.target.checked}), e.target.checked ? "Enabled" : "Disabled")}/><Chevron/></summary>
    <div className="card-body">
      <StepList plan={item.plan} apps={apps}/>
      <form className="inline-form" onSubmit={e=>{e.preventDefault();attempt(()=>editRoutine(item.id,{title}),"Renamed");}}><input aria-label="Command name" value={title} maxLength={200} onChange={e=>setTitle(e.target.value)}/><button type="submit" disabled={busy||working||title===item.title}>Rename</button></form>
      {item.parameters.map(p=><label className="field" key={p.name}>{p.name} ({p.kind})<input value={values[p.name]||""} onChange={e=>setValues({...values,[p.name]:e.target.value})}/></label>)}
      <div className="button-row">
        <button className="primary" disabled={busy||working} onClick={()=>void test()}>{working ? "Running…" : "Run"}</button>
        {item.mode !== "deterministic" && <button disabled={busy||working} onClick={()=>attempt(()=>promoteRoutine(item.id),"Now uses fixed steps")}>Use fixed steps</button>}
        <button disabled={busy||working} onClick={()=>attempt(()=>correctRoutine(item.id),"Marked wrong")}>Mark wrong</button>
        <span className="trailing"><button className="icon-button" aria-label={`Delete “${item.title}”`} title="Delete" disabled={busy||working} onClick={()=>attempt(()=>forgetRoutine(item.id))}><Trash2 size={14}/></button></span>
      </div>
      <Disclosure className="diagnostic" title="Edit steps and parameters">
        <p className="meta">Semantic JSON only: no scripts, clicks or coordinates. Parameters have a name, a kind (app, layout or room) and zero-based step indexes. Edits need a new successful run before reuse.</p>
        <textarea aria-label="Command steps" rows={8} value={plan} onChange={e=>setPlan(e.target.value)}/><textarea aria-label="Command parameters" rows={3} value={parameters} onChange={e=>setParameters(e.target.value)}/>
        <div className="button-row"><button disabled={busy||working} onClick={()=>attempt(()=>editRoutine(item.id,{plan:validatePlan(JSON.parse(plan)),parameters:JSON.parse(parameters) as Parameter[]}))}>Save revision</button></div>
      </Disclosure>
      <p className="status-line" role="status">{message}</p>
    </div>
  </details>;
}
