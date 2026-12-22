import { beforeEach, test, expect } from "bun:test";
import { saveVerifiedRoutine, routines, editRoutine, matchRoutine, bindRoutine, recordRoutineOutcome, correctRoutine, promoteRoutine, storeRoutines } from "../src/routines/store";
import { newRun } from "../src/routines/history";
import { parseLocal, type Inventory } from "../src/routines/plan";
const inventory: Inventory = { apps: [{ id: "com.t3tools.t3code", name: "T3 Code", aliases: ["t3"] }, { id: "test.claude", name: "Claude", aliases: [] }], displays: [{ id: "1", name: "Monitor", contains_pointer: true }] };
beforeEach(() => { const data = new Map(); Object.assign(globalThis, { localStorage: { getItem: (k: string) => data.get(k), setItem: (k: string,v: string) => data.set(k,v) } }); });
function run(request = "Open T3 and move it to the right", id = "one") {
  const r = newRun(id, request, {}); r.plan = parseLocal(request, inventory)!; r.status = "completed";
  r.steps = r.plan.steps.map((_,i) => ({ id: `${id}:${i}`, step: { action: "activate_app", appId: "com.t3tools.t3code" }, started: r.created, milliseconds: 1, status: "completed", outcome: { status: "success", code: "verified", message: "verified" } })); return r;
}
test("only all verified steps can be saved; reload and duplicate save retain provenance", () => {
  const r = run(); const saved = saveVerifiedRoutine(r); expect(saveVerifiedRoutine(r).id).toBe(saved.id); expect(routines()).toHaveLength(1);
  r.status = "partial"; expect(() => saveVerifiedRoutine(r)).toThrow(); r.status = "completed"; r.steps.pop(); expect(() => saveVerifiedRoutine(r)).toThrow();
});
test("title score never authorizes extra, missing, reordered or wrong-app actions", () => {
  saveVerifiedRoutine(run());
  expect(matchRoutine("Open T3 then align it right", inventory, {}).routine).toBeDefined();
  for (const query of ["Open T3", "Open Claude and move it to the right", "Open T3 and move it left", "Move T3 right then open T3", "Don't open T3 and move it to the right", "I said open T3 and move it to the right"]) expect(matchRoutine(query, inventory, {}).routine).toBeUndefined();
});
test("unique named routine works, ambiguous names abstain, renamed verified request survives", () => {
  const r = saveVerifiedRoutine(run()); editRoutine(r.id, { title: "Prepare coding workspace" });
  expect(matchRoutine("prepare coding workspace", inventory, {}).routine?.id).toBe(r.id);
  expect(matchRoutine(run().request, inventory, {}).routine?.id).toBe(r.id);
  const other = saveVerifiedRoutine(run("Open Claude and move it left", "two"), "Prepare coding workspace");
  expect(matchRoutine("prepare coding workspace", inventory, {}).routine).toBeUndefined();
  correctRoutine(other.id); expect(matchRoutine("prepare coding workspace", inventory, {}).routine?.id).toBe(r.id);
});
test("parameters validate inventory, layout, slots and missing values before execution", () => {
  const r = saveVerifiedRoutine(run()); r.parameters = [{name:"app", kind:"app", steps:[0,1]}, {name:"side",kind:"layout",steps:[1]}];
  expect(bindRoutine(r,{app:"test.claude",side:"left_half"},inventory,{}).steps[0].target).toEqual({kind:"app",appId:"test.claude"});
  for (const values of [{app:"missing.app",side:"left_half"},{app:"test.claude",side:"infinite"},{app:"test.claude"},{app:"test.claude",side:"left_half",evil:"x"}]) expect(() => bindRoutine(r,values,inventory,{})).toThrow();
});
test("edits reset eligibility; corrected and failed runs suspend reuse; duplicates do not inflate success", () => {
  const r = saveVerifiedRoutine(run()); recordRoutineOutcome(r.id,1,run()); expect(routines()[0].successes).toBe(1);
  const next = run(undefined,"two"); next.status="failed"; recordRoutineOutcome(r.id,1,next); expect(routines()[0].enabled).toBe(false);
  editRoutine(r.id,{plan:parseLocal("Open Claude",inventory)!}); expect(routines()[0].successes).toBe(0); expect(routines()[0].version).toBe(2);
});
test("repeated successes without observed state diversity never promote", () => {
  const r = saveVerifiedRoutine(run()); recordRoutineOutcome(r.id,1,run(undefined,"two")); recordRoutineOutcome(r.id,1,run(undefined,"three")); expect(() => promoteRoutine(r.id)).toThrow();
});
test("malformed stored plans are ignored and execution data is never truncated", () => {
  localStorage.setItem("operator.routines.v1",JSON.stringify([{schema:1,id:"bad",parameters:[],sourceRequests:[],provenance:[],plan:{}}])); expect(routines()).toEqual([]);
  const r = saveVerifiedRoutine(run()); storeRoutines([r]); expect(routines()[0].plan).toEqual(r.plan);
});

test("named parameters bind explicit voice values and reject absent or ambiguous values",()=>{
 const saved=saveVerifiedRoutine(run()); const parameterized={...saved,title:"Arrange an app",parameters:[{name:"app",kind:"app" as const,steps:[0,1]},{name:"side",kind:"layout" as const,steps:[1]}]};storeRoutines([parameterized]);
 const match=matchRoutine("Arrange an app with app Claude and side left",inventory,{});
 expect(match.plan?.steps[0].target).toEqual({kind:"app",appId:"test.claude"});expect((match.plan?.steps[1] as any).layout).toBe("left_half");
 expect(matchRoutine("Arrange an app",inventory,{}).routine).toBeUndefined();expect(matchRoutine("Arrange an app with app missing and side left",inventory,{}).routine).toBeUndefined();
});

test("deterministic promotion needs distinct verified states and rejects app version operator",()=>{
 const a=run(); a.steps.forEach(s=>{s.outcome!.evidence={appVersion:"1",initialState:{visible:false}};});const r=saveVerifiedRoutine(a);
 const b=run(undefined,"two");b.steps.forEach(s=>{s.outcome!.evidence={appVersion:"1",initialState:{visible:true}};});recordRoutineOutcome(r.id,1,b);
 const c=structuredClone(b);c.id="three";recordRoutineOutcome(r.id,1,c);promoteRoutine(r.id);expect(routines()[0].mode).toBe("deterministic");
 expect(matchRoutine(a.request,{...inventory,apps:inventory.apps.map(a=>({...a,version:"1"}))},{}).routine).toBeDefined();
 expect(matchRoutine(a.request,{...inventory,apps:inventory.apps.map(a=>({...a,version:"2"}))},{}).routine).toBeUndefined();
});

test("a failed routine cannot bypass reverification through Enable",()=>{
 const saved=saveVerifiedRoutine(run());const failure=run(undefined,"failed");failure.status="partial";recordRoutineOutcome(saved.id,1,failure);
 expect(()=>editRoutine(saved.id,{enabled:true})).toThrow("Run this command once");
 const success=run(undefined,"verified-again");success.source="test";recordRoutineOutcome(saved.id,1,success);
 expect(routines()[0].enabled).toBe(true);expect(routines()[0].needsVerification).toBe(false);
});
test("original provenance survives bounded run retention",()=>{
 const saved=saveVerifiedRoutine(run());for(let i=0;i<105;i++)recordRoutineOutcome(saved.id,1,run(undefined,`later-${i}`));
 expect(routines()[0].provenance).toHaveLength(100);expect(routines()[0].provenance[0]).toBe("one");expect(routines()[0].provenance.at(-1)).toBe("later-104");
});
test("a saved request colliding with a different explicit name never picks the first task list",()=>{
 const first=saveVerifiedRoutine(run());const items=routines();items[0].sourceRequests=["coding workspace"];storeRoutines(items);
 saveVerifiedRoutine(run("Open Claude and move it left","two"),"Coding workspace");
 expect(matchRoutine("Coding workspace",inventory,{}).routine).toBeUndefined();
});

 test("verified execution does not erase an interpretation correction or count as failure",()=>{
 const saved=saveVerifiedRoutine(run());correctRoutine(saved.id);
 const success=run(undefined,"corrected-test");success.source="test";recordRoutineOutcome(saved.id,2,success);
 expect(routines()[0].successes).toBe(2);expect(routines()[0].failures).toBe(0);
 expect(routines()[0].corrected).toBe(true);expect(routines()[0].enabled).toBe(false);
 expect(()=>editRoutine(saved.id,{enabled:true})).toThrow("Edit the steps");
 editRoutine(saved.id,{plan:parseLocal("Open Claude and move it left",inventory)!});
 const revised=run("Open Claude and move it left","revised");revised.source="test";recordRoutineOutcome(saved.id,3,revised);
 expect(routines()[0].corrected).toBe(false);expect(routines()[0].enabled).toBe(true);
});
test("saved routines switch rooms, with the room as an explicit parameter", () => {
  const request = "Room DLF and open T3";
  const r = newRun("room", request, {}); r.plan = parseLocal(request, inventory)!; r.status = "completed";
  r.steps = [
    { id: "room:0", step: { action: "switch_room", room: "dlf", appId: "com.nckrtl.rooms" }, started: r.created, milliseconds: 1, status: "completed", outcome: { status: "success", code: "room_completed", message: "Entered DLF" } },
    { id: "room:1", step: { action: "activate_app", appId: "com.t3tools.t3code" }, started: r.created, milliseconds: 1, status: "completed", outcome: { status: "success", code: "verified", message: "verified" } },
  ];
  const saved = saveVerifiedRoutine(r);
  expect(matchRoutine(request, inventory, {}).routine?.id).toBe(saved.id);
  expect(matchRoutine("Room Deep Work and open T3", inventory, {}).routine).toBeUndefined();
  editRoutine(saved.id, { title: "Morning" });
  saved.parameters = [{ name: "room", kind: "room", steps: [0] }];
  storeRoutines([{ ...routines()[0], parameters: saved.parameters }]);
  const bound = bindRoutine(routines()[0], { room: "deep work" }, inventory, {});
  expect(bound.steps[0]).toEqual({ action: "switch_room", room: "deep work" });
  expect(() => bindRoutine(routines()[0], { room: "--space 2" }, inventory, {})).toThrow("room");
  expect(() => bindRoutine({ ...routines()[0], parameters: [{ name: "room", kind: "room", steps: [1] }] }, { room: "dlf" }, inventory, {})).toThrow();
  expect(() => promoteRoutine(saved.id)).toThrow();
});
