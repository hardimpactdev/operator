import { test, expect } from "bun:test";
import { SequenceExecutor, type Outcome } from "../src/routines/executor";
import { parseLocal, type Inventory } from "../src/routines/plan";
const inventory: Inventory = { apps: [{ id: "com.t3tools.t3code", name: "T3", aliases: [] }], displays: [{ id: "1", name: "Screen", contains_pointer: true }] };
const plan = parseLocal("Open T3 and open its browser", inventory)!;
const ok: Outcome = { status: "success", code: "verified", message: "Verified" };
test("sequential verification, duplicate IDs and original binding", async () => {
  const engine = new SequenceExecutor(); const calls: string[] = [];
  const execute = async (s: any, id: string) => { calls.push(id); expect(s.appId).toBe("com.t3tools.t3code"); return ok; };
  const one = engine.run("same", plan, inventory, {}, execute);
  const two = engine.run("same", plan, inventory, {}, execute);
  expect(one).toBe(two); expect((await one).status).toBe("completed");
  await engine.run("same", plan, inventory, {}, execute); expect(calls).toEqual(["same:0", "same:1"]);
});
test("whole-plan validation happens before any side effects", async () => {
  const engine = new SequenceExecutor(); let calls = 0;
  const result = await engine.run("bad", { version: 1, steps: [plan.steps[0], { action: "activate_app", target: { kind: "app", appId: "unknown.app" } }] }, inventory, {}, async () => { calls++; return ok; });
  expect(result.status).toBe("rejected"); expect(result.attempted).toBe(false); expect(calls).toBe(0);
});
test("partial failure records prior success and prevents continuation", async () => {
  const engine = new SequenceExecutor(); let calls = 0;
  const result = await engine.run("partial", { version: 1, steps: [...plan.steps, plan.steps[0]] }, inventory, {}, async () => ++calls === 1 ? ok : { status: "failed", code: "missing", message: "Missing control" });
  expect(result.status).toBe("partial"); expect(result.attempted).toBe(true); expect(calls).toBe(2);
});
test("cancelled and superseded runs ignore late success", async () => {
  const engine = new SequenceExecutor(); let release!: (o: Outcome) => void; let calls = 0;
  const old = engine.run("old", plan, inventory, {}, () => { calls++; return new Promise(resolve => { release = resolve; }); });
  const fresh = engine.run("new", plan, inventory, {}, async () => ok);
  release(ok); expect((await old).status).toBe("cancelled"); expect(calls).toBe(1); expect((await fresh).status).toBe("completed");
});
test("native rejection is still an attempted action, not permission to paste", async () => {
  const engine = new SequenceExecutor();
  const result = await engine.run("error", plan, inventory, {}, async () => { throw new Error("transport lost"); });
  expect(result.status).toBe("failed"); expect(result.attempted).toBe(true); expect(result.steps).toHaveLength(1);
});

test("cross-app references retain prior verified focus as a separate precondition",async()=>{
 const inv={...inventory,apps:[...inventory.apps,{id:"test.claude",name:"Claude",aliases:[]}]};const p=parseLocal("Open T3 then move this app right",inv)!;
 const seen:any[]=[];const result=await new SequenceExecutor().run("targets",p,inv,{appId:"test.claude"},async(step,_id,_signal,previous)=>{seen.push([step.appId,previous]);return ok;});
 expect(result.status).toBe("completed");expect(seen).toEqual([["com.t3tools.t3code","test.claude"],["test.claude","com.t3tools.t3code"]]);
});
