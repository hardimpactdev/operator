import { nonActionRequest } from "./request";
import { parseLocal, resolvePlan, validatePlan, type Context, type Inventory, type Plan } from "./plan";
import { matchRoutine, type Routine } from "./store";
import type { CommandRun, DecisionRecord } from "./history";
export type Planner = (request: string, context: Context) => Promise<{plan: unknown; decision: DecisionRecord}>;
/** All candidates and complete plans are checked before any native action. */
export async function prepareRoutine(run: CommandRun, inventory: Inventory, planner: Planner | undefined, cancelled: () => boolean): Promise<{plan?: Plan; routine?: Routine}> {
  const start = performance.now();
  if (nonActionRequest(run.request)) {
    run.decisions.push({purpose:"request_kind",engine:"local",version:"1",milliseconds:0,input:{request:run.request},answer:{kind:"non_action"},reason:"Narration, information or quoted text; no actions performed"});
    return {};
  }
  const match = matchRoutine(run.request, inventory, run.context);
  run.decisions.push({purpose:"routine_title_ranking",engine:"local lexical",version:"1",milliseconds:Math.round(performance.now()-start),input:{request:run.request},answer:match.candidates.map(({id,title,score})=>({id,title,score})),reason:"Retrieval scores only, not calibrated probabilities"});
  run.decisions.push({purpose:"routine_compatibility",engine:"full semantic comparison",version:"1",milliseconds:Math.round(performance.now()-start),input:{request:run.request},answer:match.candidates,reason:match.routine ? "Full compatible routine selected" : "No compatible routine"});
  if (cancelled()) return {};
  if (match.plan && match.routine) { run.routineId=match.routine.id; run.routineVersion=match.routine.version; return {plan:match.plan,routine:match.routine}; }
  let plan = parseLocal(run.request,inventory);
  if (plan) {
    try { resolvePlan(plan,inventory,run.context); }
    catch(error) {
      run.decisions.push({purpose:"local_resolution",engine:"local",version:"1",milliseconds:0,input:{request:run.request,context:run.context},answer:{status:"rejected",plan},reason:`${String(error)}. Trying the constrained planner before any action.`});
      plan=undefined;
    }
  }
  run.decisions.push({purpose:"typed_plan",engine:"local grammar",version:"1",milliseconds:Math.round(performance.now()-start),input:{request:run.request},answer:plan??null,reason:plan ? "Complete supported plan" : "No complete supported plan"});
  if (!plan && planner) {
    const before = performance.now();
    let received = false;
    try {
      const result = await planner(run.request,run.context); received = true; run.decisions.push({...result.decision,invocation:true});
      if (cancelled()) return {};
      if ((result.plan as Plan)?.steps?.length === 0) return {};
      plan = validatePlannerPlan(result.plan, run.request);
    } catch (error) {
      run.decisions.push({purpose:"decomposition_error",invocation:!received,engine:"llm",version:"routine-planner-v2",milliseconds:Math.round(performance.now()-before),input:{request:run.request},reason:error instanceof Error ? error.message : String(error)});
      throw error;
    }
  }
  if (plan) resolvePlan(plan,inventory,run.context);
  return cancelled() ? {} : {plan};
}

export function validatePlannerPlan(value: unknown, request: string): Plan {
  if (nonActionRequest(request)) throw new Error("This request describes or asks about an action rather than requesting execution");
  const plan = validatePlan(value);
  if (plan.steps.some(s => !["activate_app","position_window","ensure_control","ensure_skill"].includes(s.action) || (s.action === "position_window" && s.displayId !== undefined))) throw new Error("Planner returned an unsupported operation");
  if (/\b(this app|this window|current app|current window)\b/i.test(request) && !plan.steps.some(s => "target" in s && s.target.kind === "current")) throw new Error("Planner did not preserve the recording-start app reference");
  return plan;
}
