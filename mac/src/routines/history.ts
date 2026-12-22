import { isTauri } from "@tauri-apps/api/core";
import { emit } from "@tauri-apps/api/event";
import type { Context, Plan } from "./plan";
import type { Execution, StepRecord } from "./executor";
export type DecisionRecord = { purpose: string; invocation?: boolean; engine: string; model?: string; version: string; milliseconds: number; input: unknown; answer?: unknown; reason?: string };
export type CommandRun = {
  version: 1; id: string; created: string; request: string; source: "voice" | "preview" | "test";
  context: Context; status: "preview" | "planning" | "running" | "completed" | "rejected" | "failed" | "partial" | "cancelled" | "dictation";
  plan?: Plan; steps: StepRecord[]; decisions: DecisionRecord[]; milliseconds: number; message: string;
  planSourceRunId?: string; routineId?: string; routineVersion?: number; correction?: string;
};
const key = "operator.commandHistory.v1";
export const historyLimit = 100;
const maxBytes = 2_000_000;

/** Best-effort secret masking, not a guarantee that arbitrary dictated secrets can be identified. */
export function sanitize(value: unknown, depth = 0): unknown {
  if (depth > 10) return "[depth limit]";
  if (typeof value === "string") return value.slice(0, 12000)
    .replace(/\b(?:Bearer\s+)[\w.\-+/=]+/gi, "Bearer [redacted]")
    .replace(/\b(api[_ -]?key|password|secret|access[_ -]?token|authorization)\s*[:=]\s*[^\s,;]+/gi, "$1=[redacted]")
    .replace(/\bsk-[\w-]{12,}\b/g, "[redacted]");
  if (Array.isArray(value)) return value.slice(0, 260).map(v => sanitize(v, depth + 1));
  if (value && typeof value === "object") return Object.fromEntries(Object.entries(value).slice(0, 260).map(([k, v]) => [k, /^(?:api.?key|password|secret|access.?token|refresh.?token|authorization|screenshot|html)$/i.test(k) ? "[redacted]" : sanitize(v, depth + 1)]));
  return value;
}
export function readHistory(): CommandRun[] {
  try {
    const value = JSON.parse(localStorage.getItem(key) || "[]");
    return Array.isArray(value) ? value.filter(r => r?.version === 1 && typeof r.id === "string" && typeof r.request === "string" && typeof r.created === "string" && typeof r.status === "string" && Number.isFinite(r.milliseconds) && r.context && Array.isArray(r.steps) && Array.isArray(r.decisions)).slice(0, historyLimit) : [];
  } catch { return []; }
}
export function writeHistory(runs: CommandRun[]): boolean {
  let kept = sanitize(runs.slice(0, historyLimit)) as CommandRun[];
  // A single pathological diagnostic cannot exceed the total retention budget.
  kept = kept.map(run => JSON.stringify(run).length > 250_000 ? { ...run, decisions: [{ purpose: "retention", engine: "local", version: "1", milliseconds: 0, input: null, reason: "Oversized decision details omitted (250 KB per run limit)" }], steps: run.steps.slice(0, 6) } : run);
  while (kept.length && JSON.stringify(kept).length > maxBytes) kept = kept.slice(0, -1);
  try {
    if (runs.length && !kept.length) throw new Error("History entry exceeded retention limit");
    localStorage.setItem(key, JSON.stringify(kept));
    if (isTauri()) void emit("routine-history").catch(() => {});
    if (typeof window !== "undefined" && typeof window.dispatchEvent === "function") window.dispatchEvent(new Event("operator-command-history"));
    return true;
  } catch {
    if (typeof window !== "undefined" && typeof window.dispatchEvent === "function") window.dispatchEvent(new Event("operator-command-history-error"));
    return false;
  }
}
export function saveRun(run: CommandRun) { return writeHistory([run, ...readHistory().filter(r => r.id !== run.id)]); }
/** Records from before 2026-09-30 may name the removed Laya (local) and Jev (remote) command routers. */
export function invocationCounts(run: CommandRun) {
  const invocations = run.decisions.filter(d => d.invocation === true);
  return { inferenceAttempts: invocations.length, remoteAttempts: invocations.filter(d=>["llm","jev"].includes(d.engine)).length, localAttempts: invocations.filter(d=>d.engine==="laya").length };
}
export function newRun(id: string, request: string, context: Context, source: CommandRun["source"] = "voice"): CommandRun {
  return { version: 1, id, request, context, source, created: new Date().toISOString(), status: "planning", decisions: [], steps: [], milliseconds: 0, message: "Checking command" };
}
export function completeRun(run: CommandRun, result: Execution) {
  Object.assign(run, { status: result.status, steps: result.steps, message: result.message, milliseconds: result.milliseconds });
  return saveRun(run);
}
export function diagnostic(run: CommandRun) { return JSON.stringify(sanitize({...run,counts:invocationCounts(run)}), null, 2); }
