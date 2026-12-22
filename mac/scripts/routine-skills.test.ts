import {test,expect} from "bun:test";
import {resolvePlan,validatePlan,type Inventory} from "../src/routines/plan";
import {validatePlannerPlan} from "../src/routines/prepare";
const inventory:Inventory={controlTrial:true,apps:[{id:"com.apple.clock",name:"Clock",aliases:[]},{id:"com.apple.calculator",name:"Calculator",aliases:[]}],displays:[]};
const plan={version:2,steps:[{action:"activate_app",target:{kind:"app",appId:"com.apple.clock"}},{action:"ensure_skill",target:{kind:"previous"},skill:"select_tab",desired:"Stopwatch"}]};
test("registered steps resolve previous and require an explicit trial",()=>{
 expect(resolvePlan(plan,inventory,{})[1].appId).toBe("com.apple.clock");
 expect(()=>resolvePlan(plan,{...inventory,controlTrial:false},{})).toThrow();
 expect(()=>validatePlan({...plan,version:1})).toThrow();
});
test("unknown apps, desired states, coordinates and authorization cannot enter a plan",()=>{
 for(const patch of [{desired:"Start timer"},{skill:"click"},{authorized:true},{x:1},{desired:"visible"}]) {
  expect(()=>resolvePlan({...plan,steps:[plan.steps[0],{...plan.steps[1],...patch}]},inventory,{})).toThrow();
 }
});
test("current remains recording-start app and complete planner schema is checked",()=>{
 const current={version:2,steps:[{action:"ensure_skill",target:{kind:"current"},skill:"sidebar",desired:"visible"}]};
 expect(resolvePlan(validatePlannerPlan(current,"Show the sidebar in this app"),inventory,{appId:"com.apple.calculator"})[0].appId).toBe("com.apple.calculator");
 expect(()=>resolvePlan(current,inventory,{appId:"com.apple.clock"})).toThrow();
 expect(()=>validatePlannerPlan(plan,"Show a tab in this app")).toThrow();
});

test("informational requests cannot execute even when a planner returns commands",()=>{
 for(const request of ["Tell me how to open Clock and select Stopwatch","I usually open Calculator and show its sidebar","Yesterday I opened Clock","Write open Calculator"])expect(()=>validatePlannerPlan(plan,request)).toThrow();
});
import {prepareRoutine} from "../src/routines/prepare";
import {newRun} from "../src/routines/history";
test("non-action gate never calls a planner or retrieves a routine",async()=>{
 const run=newRun('narration','Tell me how to open Clock and select Stopwatch',{});
 let called=false;
 expect(await prepareRoutine(run,inventory,async()=>{called=true;throw Error('Must not call')},()=>false)).toEqual({});
 expect(called).toBe(false);expect(run.decisions[0].purpose).toBe('request_kind');
});
import {parseLocal,isCompoundOrControl} from "../src/routines/plan";
test("standalone selection enters trial route and binds the recording-start window's app",()=>{
 expect(isCompoundOrControl('Select Alarms',true)).toBe(true);
 expect(isCompoundOrControl('Select Alarms',false)).toBe(false);
 const plan=parseLocal('Select Alarms',inventory)!;
 expect(resolvePlan(plan,inventory,{appId:'com.apple.clock'})[0]).toEqual({action:'ensure_skill',appId:'com.apple.clock',recordingWindow:true,skill:'select_tab',desired:'Alarms'});
 expect(()=>resolvePlan(plan,inventory,{appId:'com.apple.calculator'})).toThrow();
 const compound=parseLocal('Open Clock and select Stopwatch',inventory)!;
 expect(compound.steps).toHaveLength(2);
 expect(resolvePlan(compound,inventory,{appId:'com.apple.calculator'})[1].appId).toBe('com.apple.clock');
 expect(isCompoundOrControl('Open google.com',true)).toBe(false);
});
test("open stays on app routing; unsupported local control targets try planning before action",async()=>{
 expect(isCompoundOrControl("Open stopwatch",true)).toBe(false);
 expect(isCompoundOrControl("Click Alarms",true)).toBe(true);
 expect(isCompoundOrControl("Select the alarm tab",true)).toBe(true);
 const selection=newRun('select-stopwatch','Select stopwatch',{appId:'com.apple.calculator'});
 let calls=0;
 const result=await prepareRoutine(selection,inventory,async()=>{calls++;return {plan:{version:2,steps:[]},decision:{purpose:"decomposition",engine:"llm",version:"test",milliseconds:0,input:null}};},()=>false);
 expect(calls).toBe(1);expect(result.plan).toBeUndefined();
 expect(selection.decisions.some(d=>d.purpose==="local_resolution")).toBe(true);
});
