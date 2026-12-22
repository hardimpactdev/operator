import { beforeEach,test,expect } from "bun:test";
import { prepareRoutine } from "../src/routines/prepare";
import { newRun } from "../src/routines/history";
import { parseLocal,type Inventory } from "../src/routines/plan";
const inv:Inventory={apps:[{id:"com.t3tools.t3code",name:"T3",aliases:[]}],displays:[{id:"1",name:"Screen",contains_pointer:true}]};
beforeEach(()=>{Object.assign(globalThis,{localStorage:{getItem:()=>null,setItem:()=>{}}});});
test("local compound avoids planner; unsupported adapter validates before actions",async()=>{
 let calls=0;const r=newRun("1","Open T3 and open its browser",{});
 expect((await prepareRoutine(r,inv,async()=>{calls++;throw new Error();},()=>false)).plan?.steps).toHaveLength(2);expect(calls).toBe(0);
});
test("late planner completion after cancellation cannot produce a plan",async()=>{
 let cancel=false;let done!:(x:any)=>void;const r=newRun("2","Bring T3 up and reveal its browser",{});
 const result=prepareRoutine(r,inv,()=>new Promise(resolve=>done=resolve),()=>cancel);cancel=true;done({plan:parseLocal("Open T3",inv),decision:{purpose:"decomposition"}});expect(await result).toEqual({});
});
test("malformed, unsupported and unavailable planner outputs fail closed and log errors",async()=>{
 for(const plan of [{version:1,steps:[{action:"shell"}]},{version:1,steps:[{action:"activate_app",target:{kind:"app",appId:"missing.app"}}]}]) {
 const r=newRun("3","Bring up T3 and its browser",{});await expect(prepareRoutine(r,inv,async()=>({plan,decision:{purpose:"decomposition",engine:"llm",version:"1",milliseconds:1,input:null}}),()=>false)).rejects.toThrow();expect(r.decisions.some(d=>d.purpose==="decomposition")).toBe(true);
 }
 const r=newRun("4","Bring T3 up and show browser",{});await expect(prepareRoutine(r,inv,async()=>{throw new Error("timeout");},()=>false)).rejects.toThrow("timeout");expect(r.decisions.at(-1)?.reason).toBe("timeout");
});
test("planner abstention is preserved",async()=>{
 const r=newRun("5","Don't open T3 and its browser",{});const result=await prepareRoutine(r,inv,async()=>({plan:{version:1,steps:[]},decision:{purpose:"decomposition",engine:"llm",version:"1",milliseconds:1,input:null}}),()=>false);expect(result.plan).toBeUndefined();
});

test("planner must preserve explicit current references and cannot expand its action schema",async()=>{
 const {validatePlannerPlan}=await import("../src/routines/prepare");
 expect(()=>validatePlannerPlan({version:1,steps:[{action:"activate_app",target:{kind:"app",appId:"com.t3tools.t3code"}},{action:"position_window",target:{kind:"previous"},layout:"bottom_half"}]},"Activate T3 and shift this app into the bottom half")).toThrow("reference");
 expect(()=>validatePlannerPlan({version:1,steps:[{action:"kill_app",target:{kind:"current"}}]},"kill this app")).toThrow("unsupported");
});


test("short tiling directions prepare without a model request",async()=>{
  for(const phrase of ["Right", "Top-right"]){
    let calls=0;
    const run=newRun("short-tiling",phrase,{appId:"com.t3tools.t3code",pointerDisplayId:"1"});
    const result=await prepareRoutine(run,inv,async()=>{calls++;throw new Error("must remain local");},()=>false);
    expect(result.plan?.steps[0].action).toBe("position_window");
    expect(calls).toBe(0);
  }
});
