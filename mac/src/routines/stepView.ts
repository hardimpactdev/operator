import type { CommandRun } from "./history";
import type { StepRecord } from "./executor";
import type { Step } from "./plan";
export type VisibleStep = { title: string; target: string; appId?: string; status: StepRecord["status"] | "waiting" | "not_run"; milliseconds?: number; reason: string; code?: string };
export function stepTitle(step: Step | StepRecord["step"]) {
  switch (step.action) {
    case "activate_app": return "Open app";
    case "position_window": return step.layout ? `Position window · ${step.layout.replaceAll("_", " ")}${step.displayId ? " on another display" : ""}` : "Move window to another display";
    case "ensure_skill": return `${step.skill === "sidebar" ? "Sidebar" : "Select tab"} · ${step.desired}`;
    case "ensure_control": return step.control === "terminal" ? "Show terminal" : "Open integrated browser";
    case "close_window": return "Close window";
    case "quit_app": return "Quit app";
    case "kill_app": return "Force quit app";
    case "switch_room": return `Switch room · ${step.room ?? "requested room"}`;
    case "open_link": return "Open link";
    case "open_url": return "Open website";
  }
}
export function visibleSteps(run: CommandRun): VisibleStep[] {
  const steps = run.plan?.steps || run.steps.map(record => record.step);
  let previousAppId: string | undefined;
  return steps.map((planned, index) => {
    const record = run.steps[index];
    const step = record?.step || planned;
    const plannedStep = run.plan?.steps[index];
    const reference = plannedStep && "target" in plannedStep ? plannedStep.target : undefined;
    const link = step.action === "open_link" || step.action === "open_url";
    const appId = step.action === "open_url" ? step.browserId : link ? undefined : record?.step.appId || (reference?.kind === "app" ? reference.appId : reference?.kind === "current" ? run.context.appId : previousAppId);
    previousAppId = step.action === "switch_room" || link ? undefined : appId;
    const target = link ? step.url ?? "Link" : step.action === "switch_room" ? "Rooms" : appId === run.context.appId && run.context.appName ? run.context.appName : appId || (reference?.kind === "current" ? "Recording-start app" : reference?.kind === "previous" ? "Previous step’s app" : "Target app");
    const waiting = ["planning", "running", "preview"].includes(run.status);
    return {
      title: stepTitle(step), target, appId,
      status: record?.status || (waiting ? "waiting" : "not_run"),
      milliseconds: record?.milliseconds,
      reason: record?.outcome?.message || (record?.status === "running" ? "Waiting for the app to confirm the result." : record ? "No additional details recorded." : waiting ? "This step has not started." : "Didn’t run because the command stopped before this step."),
      code: record?.outcome?.code,
    };
  });
}
