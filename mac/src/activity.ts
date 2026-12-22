import { isTauri } from "@tauri-apps/api/core";
import { emit } from "@tauri-apps/api/event";
export type ActivityMode = "transcriptions" | "routines";
export function lastActivity(): ActivityMode {
  const saved = localStorage.getItem("operator.lastActivity");
  if (saved === "routines" || saved === "transcriptions") return saved;
  // Existing installations have history but no last-mode preference yet.
  try {
    const commands = JSON.parse(localStorage.getItem("operator.commandHistory.v1") || "[]") as {id:string;created:string;source:string}[];
    const transcripts = JSON.parse(localStorage.getItem("operator.runs") || "[]") as {id:string;created:string;mode?:string}[];
    const ids = new Set(commands.map(run=>run.id));
    const latest = [...commands.filter(run=>run.source === "voice").map(run=>({created:run.created,mode:"routines" as const})), ...transcripts.map(run=>({created:run.created,mode:run.mode === "routine" || ids.has(run.id) ? "routines" as const : "transcriptions" as const}))].sort((a,b)=>Date.parse(b.created)-Date.parse(a.created));
    return latest[0]?.mode || "transcriptions";
  } catch { return "transcriptions"; }
}
export function markActivity(mode: ActivityMode) {
  localStorage.setItem("operator.lastActivity", mode);
  if (isTauri()) void emit("operator-activity", mode);
}
