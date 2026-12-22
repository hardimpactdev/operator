import { AppIcon } from "./AppIcon";
import type { CommandRun } from "./history";
import { visibleSteps, type VisibleStep } from "./stepView";
import { Chevron, StatusIcon, type Tone } from "../ui";
const statusLabels = { completed: "Done", skipped: "Already done", running: "Running", failed: "Failed", cancelled: "Cancelled", waiting: "Waiting", not_run: "Not run" };
const tones: Record<VisibleStep["status"], Tone> = { completed: "success", skipped: "success", running: "running", failed: "failed", cancelled: "cancelled", waiting: "neutral", not_run: "neutral" };
export function StepTimeline({run}: {run: CommandRun}) {
  const steps = visibleSteps(run);
  if (!steps.length) return null;
  return <ol className="steps" aria-label="Command steps">{steps.map((step,index) => <li key={index}>
    <details className={`step ${["waiting", "not_run"].includes(step.status) ? "dim" : ""}`}>
      <summary><StatusIcon tone={tones[step.status]} label={statusLabels[step.status]}/><AppIcon appId={step.appId} name={step.target}/><span className="step-title">{step.title}</span><span className="step-status">{statusLabels[step.status]}</span><Chevron/></summary>
      <div className="step-body"><p>{step.reason}</p>{step.milliseconds !== undefined && <span className="meta">{step.milliseconds} ms{step.code ? ` · ${step.code === "context_changed" ? "context changed" : step.code === "context_unavailable" ? "context unavailable" : step.code === "thread_changed" ? "legacy log: thread changed or context unavailable" : step.code.replaceAll("_", " ")}` : ""}</span>}</div>
    </details>
  </li>)}</ol>;
}
