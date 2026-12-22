import { resolvePlan, type Context, type Inventory, type Plan, type ResolvedStep } from "./plan";

import { actionContract, type ActionContract } from "./contracts";

export type Outcome = { status: "success" | "failed" | "partial"; code: string; message: string; evidence?: unknown; skipped?: boolean };
export type StepRecord = { id: string; contract?: ActionContract; step: ResolvedStep; started: string; milliseconds: number; status: "running" | "completed" | "failed" | "cancelled" | "skipped"; outcome?: Outcome };
export type Execution = { status: "completed" | "rejected" | "failed" | "partial" | "cancelled"; steps: StepRecord[]; attempted: boolean; message: string; milliseconds: number };
export type Execute = (step: ResolvedStep, requestId: string, signal: AbortSignal, previousAppId?: string) => Promise<Outcome>;

/** Owns one active sequence. Duplicate IDs never dispatch twice, including after completion. */
export class SequenceExecutor {
  private runs = new Map<string, Promise<Execution>>();
  private active?: { id: string; controller: AbortController };
  cancel() { this.active?.controller.abort(); }
  run(id: string, plan: Plan, inventory: Inventory, context: Context, execute: Execute, onStep: (record: StepRecord) => void = () => {}): Promise<Execution> {
    const existing = this.runs.get(id);
    if (existing) return existing;
    this.cancel();
    const controller = new AbortController();
    this.active = { id, controller };
    const promise = this.perform(id, plan, inventory, context, execute, controller.signal, onStep).finally(() => {
      if (this.active?.id === id) this.active = undefined;
    });
    this.runs.set(id, promise);
    // Retain recent completed IDs to reject duplicate worker results without unbounded growth.
    if (this.runs.size > 200) this.runs.delete(this.runs.keys().next().value!);
    return promise;
  }
  private async perform(id: string, plan: Plan, inventory: Inventory, context: Context, execute: Execute, signal: AbortSignal, onStep: (record: StepRecord) => void): Promise<Execution> {
    const start = performance.now();
    const records: StepRecord[] = [];
    let attempted = false;
    const finish = (status: Execution["status"], message: string): Execution => ({ status, message, steps: records, attempted, milliseconds: Math.round(performance.now() - start) });
    let steps: ResolvedStep[];
    try { steps = resolvePlan(plan, inventory, context); }
    catch (error) { return finish("rejected", error instanceof Error ? error.message : "Invalid plan"); }
    let previousAppId = context.appId;
    for (const [index, step] of steps.entries()) {
      if (signal.aborted) return finish("cancelled", "Command cancelled");
      const record: StepRecord = { contract: actionContract(step), id: `${id}:${index}`, step, started: new Date().toISOString(), milliseconds: 0, status: "running" };
      records.push(record); onStep(structuredClone(record));
      const stepStart = performance.now();
      // Attempt means an action might have reached the native process. Never paste after this point.
      attempted = true;
      try {
        const outcome = await execute(step, record.id, signal, previousAppId);
        record.outcome = outcome;
        record.status = signal.aborted ? "cancelled" : outcome.status === "success" ? outcome.skipped ? "skipped" : "completed" : "failed";
      } catch (error) {
        record.status = signal.aborted ? "cancelled" : "failed";
        record.outcome = { status: "failed", code: signal.aborted ? "cancelled" : "execution_error", message: error instanceof Error ? error.message : "Action failed" };
      }
      record.milliseconds = Math.round(performance.now() - stepStart);
      onStep(structuredClone(record));
      if (signal.aborted) return finish("cancelled", "Command cancelled");
      if (record.status === "failed") return finish(records.some(r => r.status === "completed" || r.status === "skipped") || record.outcome?.status === "partial" ? "partial" : "failed", record.outcome?.message || "Action failed");
      previousAppId = ["close_window","quit_app","kill_app","switch_room","open_link","open_url"].includes(step.action) ? undefined : step.appId;
    }
    return finish("completed", `${records.length} step${records.length === 1 ? "" : "s"} verified`);
  }
}
