import { normalized, parseLocal, resolvePlan, validatePlan, validRoom, type Context, type Inventory, type Layout, type Plan } from "./plan";
import { sanitize, type CommandRun } from "./history";
import { contractVersion } from "./contracts";
export type Parameter = { name: string; kind: "app" | "layout" | "room"; steps: number[] };
export type Routine = {
  schema: 1; contractVersion?: string; id: string; version: number; title: string; description: string; plan: Plan;
  parameters: Parameter[]; sourceRequests: string[]; provenance: string[]; enabled: boolean; needsVerification?: boolean;
  successes: number; failures: number; corrected: boolean; lastVerified: string;
  mode: "verified" | "deterministic"; stateEvidence: string[]; appVersions?: Record<string, string>;
};
const key = "operator.routines.v1";
export function routines(): Routine[] {
  try {
    const data = JSON.parse(localStorage.getItem(key) || "[]");
    return Array.isArray(data) ? data.filter(r => {
      try { return r?.schema === 1 && typeof r.id === "string" && typeof r.title === "string" && typeof r.enabled === "boolean" && Number.isInteger(r.version) && Number.isFinite(r.successes) && Number.isFinite(r.failures) && Array.isArray(r.stateEvidence) && Array.isArray(r.sourceRequests) && r.sourceRequests.every((s: unknown) => typeof s === "string") && Array.isArray(r.provenance) && !!validatePlan(r.plan) && (validateParameters(r.parameters, r.plan), true); }
      catch { return false; }
    }).slice(0, 100) : [];
  } catch { return []; }
}
export function storeRoutines(items: Routine[]) {
  if (items.length > 100) throw new Error("You can save up to 100 commands");
  for (const item of items) validatePlan(item.plan);
  const encoded = JSON.stringify(items);
  if (encoded.length > 1_000_000) throw new Error("Saved commands are full. Delete ones you no longer use.");
  localStorage.setItem(key, encoded);
  if (typeof window !== "undefined" && typeof window.dispatchEvent === "function") window.dispatchEvent(new Event("operator-routines"));
}
export function saveVerifiedRoutine(run: CommandRun, title = run.request): Routine {
  if (run.status !== "completed" || !run.plan || run.steps.length !== run.plan.steps.length || run.steps.some(s => !["completed", "skipped"].includes(s.status) || s.outcome?.status !== "success") || run.correction) throw new Error("Only commands that finished successfully can be saved");
  title = String(sanitize(title));
  const plan = validatePlan(run.plan);
  const items = routines();
  const existing = items.find(r => !r.corrected && JSON.stringify(r.plan) === JSON.stringify(plan) && r.sourceRequests.includes(normalized(run.request)));
  if (existing) return existing;
  if (!title.trim() || title.length > 200) throw new Error("Names need 1–200 characters");
  const routine: Routine = { schema: 1, contractVersion, id: crypto.randomUUID(), version: 1, title: title.trim(), description: String(sanitize(run.request)).slice(0, 1200), plan,
    parameters: [], sourceRequests: [normalized(String(sanitize(run.request)))], provenance: [run.id], enabled: true, successes: 1, failures: 0, corrected: false, lastVerified: run.created, mode: "verified", stateEvidence: initialStates(run), appVersions: appVersions(run) };
  storeRoutines([routine, ...items]); return routine;
}
export function editRoutine(id: string, patch: { title?: string; plan?: Plan; parameters?: Parameter[]; enabled?: boolean }) {
  const items = routines(); const item = items.find(r => r.id === id); if (!item) throw new Error("This saved command no longer exists");
  if (patch.title !== undefined && (!patch.title.trim() || patch.title.length > 200)) throw new Error("Names need 1–200 characters");
  if (patch.enabled && item.corrected) throw new Error("Edit the steps and run it once before turning it back on");
  if (patch.enabled && (item.needsVerification || item.successes === 0)) throw new Error("Run this command once before turning it on");
  const plan = patch.plan ? validatePlan(patch.plan) : item.plan;
  const parameters = patch.parameters ?? item.parameters;
  validateParameters(parameters, plan);
  const changedPlan = JSON.stringify(plan) !== JSON.stringify(item.plan) || JSON.stringify(parameters) !== JSON.stringify(item.parameters);
  Object.assign(item, patch, { plan, parameters, version: item.version + 1 });
  if (changedPlan) Object.assign(item, { successes: 0, failures: 0, sourceRequests: [], stateEvidence: [], mode: "verified", enabled: false, needsVerification: true, corrected: false, lastVerified: "" });
  storeRoutines(items);
}
function validateParameters(parameters: Parameter[], plan: Plan) {
  if (!Array.isArray(parameters) || parameters.length > 6) throw new Error("Invalid parameters");
  const slots = new Set<string>(); const names = new Set<string>();
  for (const p of parameters) {
    if (!/^[a-z][a-z0-9_]{0,30}$/.test(p.name) || names.has(p.name) || !["app", "layout", "room"].includes(p.kind) || !Array.isArray(p.steps) || !p.steps.length) throw new Error("Invalid parameter");
    names.add(p.name);
    for (const index of p.steps) {
      const step = plan.steps[index]; const slot = `${index}:${p.kind}`;
      if (!Number.isInteger(index) || !step || slots.has(slot) || (p.kind === "layout" && step.action !== "position_window") || (p.kind === "app" && !("target" in step)) || ((p.kind === "room") !== (step.action === "switch_room"))) throw new Error("Invalid or overlapping parameter step");
      slots.add(slot);
    }
  }
}
export function bindRoutine(routine: Routine, values: Record<string, string>, inventory: Inventory, context: Context): Plan {
  const plan = validatePlan(routine.plan); validateParameters(routine.parameters, plan);
  for (const name of Object.keys(values)) if (!routine.parameters.some(p => p.name === name)) throw new Error("Unknown parameter");
  for (const p of routine.parameters) {
    const value = values[p.name]; if (!value) throw new Error(`Missing parameter: ${p.name}`);
    for (const index of p.steps) {
      const step = plan.steps[index];
      if (step.action === "switch_room") {
        if (!validRoom(value)) throw new Error(`Invalid room for parameter ${p.name}`);
        step.room = value;
      } else if (p.kind === "app" && "target" in step) step.target = { kind: "app", appId: value };
      else if (step.action === "position_window") step.layout = value as Layout;
    }
  }
  resolvePlan(plan, inventory, context); return plan;
}
function titleScore(request: string, title: string) {
  const a = normalized(request), b = normalized(title);
  if (a === b) return 1;
  const words = (s: string) => new Set(s.split(/\W+/).filter(w => w.length > 1 && !["the", "and", "then", "its"].includes(w)));
  const x = words(a), y = words(b);
  const overlap = [...x].filter(w => y.has(w)).length;
  return overlap / Math.max(1, new Set([...x, ...y]).size);
}
export type Match = { routine?: Routine; plan?: Plan; candidates: { id: string; title: string; score: number; compatible: boolean; reason: string }[] };
/** Title rank is retrieval only. Stage two compares all resolved semantic steps. */
export function matchRoutine(request: string, inventory: Inventory, context: Context): Match {
  const query = normalized(request);
  if (/^(?:do not|don't|never|i said|i usually|someone|type|write)\b/.test(query) || request.includes('"')) return {candidates:[]};
  const proposed = parseLocal(request, inventory);
  const candidates = routines().filter(r => r.enabled && !r.corrected && !r.needsVerification && r.successes > 0).map(routine => ({ routine, score: Math.max(titleScore(request, routine.title), routine.sourceRequests.includes(query) || (routine.parameters.length > 0 && query.startsWith(normalized(routine.title) + " with ")) ? 1 : 0) })).filter(c => c.score >= 0.2).sort((a,b) => b.score-a.score).slice(0, 5);
  const result: Match = { candidates: [] };
  const exactNames = candidates.filter(c => normalized(c.routine.title) === query);
  for (const { routine, score } of candidates) {
    let compatible = false; let reason = "No full-step match";
    try {
      const binding = namedBinding(request, routine, inventory, context);
      const candidatePlan = binding ?? routine.plan;
      if (routine.parameters.length && !binding) throw new Error("Say a value for each parameter");
      const stored = resolvePlan(candidatePlan, inventory, context);
      if (routine.mode === "deterministic" && (routine.contractVersion !== contractVersion || !routine.appVersions || stored.some(s => !routine.appVersions?.[s.appId] || inventory.apps.find(a => a.id === s.appId)?.version !== routine.appVersions[s.appId]))) throw new Error("App or executor version changed or unavailable; verify the routine again");
      if (binding) { compatible = candidates.filter(c => normalized(c.routine.title) === normalized(routine.title)).length === 1; reason = compatible ? "Unique explicit name and validated typed parameter values" : "More than one saved command has this name"; }
      else if (proposed) { compatible = JSON.stringify(resolvePlan(proposed, inventory, context)) === JSON.stringify(stored); reason = compatible ? "All resolved steps match in order" : "Steps, targets, or parameters differ"; }
      else if (exactNames.length === 1 && normalized(routine.title) === query) { compatible = true; reason = "Unique explicit routine name; stored steps validated"; }
      else if (routine.sourceRequests.includes(query)) { compatible = true; reason = "Exact previously verified request; stored steps validated"; }
    } catch (error) { reason = error instanceof Error ? error.message : "Invalid saved command"; }
    result.candidates.push({ id: routine.id, title: routine.title, score, compatible, reason });
    if (compatible && !result.routine) { result.routine = routine; result.plan = namedBinding(request,routine,inventory,context) ?? validatePlan(routine.plan); }
  }
  const compatible = result.candidates.filter(c=>c.compatible);
  if (compatible.length > 1) {
    const plans = compatible.map(c=>candidates.find(candidate=>candidate.routine.id===c.id)!.routine).map(r=>JSON.stringify(resolvePlan(namedBinding(request,r,inventory,context)??r.plan,inventory,context)));
    if (new Set(plans).size > 1) {
      delete result.routine;delete result.plan;
      for (const c of compatible) {c.compatible=false;c.reason="Ambiguous match: compatible names or prior requests resolve to different task lists";}
    }
  }
  return result;
}
export function recordRoutineOutcome(id: string, version: number, run: CommandRun) {
  const items = routines(); const r = items.find(r => r.id === id && r.version === version);
  if (!r || r.provenance.includes(run.id)) return;
  r.provenance = [r.provenance[0], ...r.provenance.slice(1).concat(run.id).slice(-99)];
  const versions = appVersions(run);
  if (run.status === "completed" && Object.keys(versions).length && (JSON.stringify(versions) !== JSON.stringify(r.appVersions ?? {}) || r.contractVersion !== contractVersion)) { r.stateEvidence=[];r.successes=0;r.mode="verified"; }
  if (run.status === "completed" && !run.correction && run.steps.length === r.plan.steps.length && run.steps.every(s => s.outcome?.status === "success")) { r.successes++; if (run.source === "test" && !r.corrected) { r.enabled = true; r.needsVerification = false; } r.lastVerified = new Date().toISOString(); r.stateEvidence = [...new Set([...r.stateEvidence, ...initialStates(run)])].slice(-20); r.appVersions = appVersions(run); r.contractVersion = contractVersion; }
  else if (run.status !== "cancelled") { r.failures++; r.mode = "verified"; r.enabled = false; r.needsVerification = true; }
  storeRoutines(items);
}
export function correctRoutine(id: string) {
  const items = routines(); const r = items.find(r => r.id === id);
  if (r) { r.corrected = true; r.enabled = false; r.mode = "verified"; r.version++; storeRoutines(items); }
}
export function promoteRoutine(id: string) {
  const items = routines(); const r = items.find(r => r.id === id);
  if (!r || r.contractVersion !== contractVersion || r.corrected || r.failures || r.successes < 3 || new Set(r.stateEvidence).size < 2) throw new Error("Promotion needs at least three verified runs across two observed initial states, with no failures or corrections");
  const plan = validatePlan(r.plan);
  if (plan.steps.some(s => ["close_window","quit_app","kill_app","ensure_skill","switch_room","open_link","open_url"].includes(s.action)) || !r.appVersions || !Object.keys(r.appVersions).length) throw new Error("This plan has no verified deterministic compilation path");
  r.mode = "deterministic"; r.version++; storeRoutines(items);
}

function initialStates(run: CommandRun): string[] {
  const states = run.steps.map(s => {
    const evidence = s.outcome?.evidence as { initialState?: unknown; appVersion?: string } | undefined;
    return evidence?.initialState && evidence.appVersion ? { appId: s.step.appId, action: s.step.action, state: evidence.initialState, appVersion: evidence.appVersion } : null;
  });
  return states.every(Boolean) && states.length ? [JSON.stringify(states)] : [];
}
export function forgetRoutine(id: string) { storeRoutines(routines().filter(r => r.id !== id)); }
export function hasRoutineName(request: string) {
  return routines().some(r => r.enabled && !r.corrected && (normalized(r.title) === normalized(request) || r.sourceRequests.includes(normalized(request)) || (r.parameters.length > 0 && normalized(request).startsWith(normalized(r.title) + " with "))));
}

function appVersions(run: CommandRun): Record<string,string> {
  return Object.fromEntries(run.steps.flatMap(s => {
    const v = (s.outcome?.evidence as { appVersion?: string } | undefined)?.appVersion;
    return v && v !== "unknown" ? [[s.step.appId,v]] : [];
  }));
}

/** Explicit parameter syntax only; no guessing which app/layout a free-form value refers to. */
function namedBinding(request: string, routine: Routine, inventory: Inventory, context: Context): Plan | undefined {
  const prefix = normalized(routine.title) + " with ";
  if (!routine.parameters.length || !normalized(request).startsWith(prefix)) return undefined;
  const tail = normalized(request).slice(prefix.length);
  const markers = routine.parameters.map(p=>p.name).join("|");
  const parts = tail.split(new RegExp(`\\s+and\\s+(?=(?:${markers})\\s)`));
  const values: Record<string,string> = {};
  for (const part of parts) {
    const space=part.indexOf(" ");const name=part.slice(0,space);const value=part.slice(space+1);
    const param=routine.parameters.find(p=>p.name===name);
    if (!param || values[name] || space<1) throw new Error("Invalid or duplicate named parameter");
    if(param.kind==="app") {
      const apps=inventory.apps.filter(a=>[a.id,a.name,...a.aliases].some(n=>normalized(n)===value));
      if(apps.length!==1)throw new Error("Parameter app is missing or ambiguous");values[name]=apps[0].id;
    } else if(param.kind==="room") {
      values[name]=value;
    } else {
      const layouts:Record<string,string>={left:"left_half",right:"right_half",top:"top_half",bottom:"bottom_half","top left":"top_left","top right":"top_right","bottom left":"bottom_left","bottom right":"bottom_right","full screen":"maximize",fullscreen:"maximize"};
      values[name]=layouts[value]??value;
    }
  }
  return bindRoutine(routine,values,inventory,context);
}
