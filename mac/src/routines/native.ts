import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import type { Outcome, Execute } from "./executor";
import { controlTrial, withTrial } from "./skills";
import type { Inventory } from "./plan";

/** Apps, displays, rooms and links, plus the spoken web address candidates of this request. */
export async function commandInventory(text: string): Promise<Inventory> {
  const [inventory, urls] = await Promise.all([invoke<Inventory>("routine_inventory"), invoke<unknown>("url_candidates", { text }).catch(() => [])]);
  return { ...withTrial(inventory), urls: Array.isArray(urls) ? urls.filter((u): u is string => typeof u === "string") : [] };
}

type RoomSwitch = { version: number; status: "completed" | "partial" | "failed"; room?: string; message: string };
/** Rooms verifies its own switch (windows placed, app state shown) and answers with a versioned result. */
async function switchRoom(room: string, signal: AbortSignal): Promise<Outcome> {
  if (signal.aborted) return { status: "failed", code: "cancelled", message: "Command cancelled" };
  try {
    const result = await invoke<RoomSwitch>("switch_room", { room });
    // A switch that already started finishes; cancellation stops the steps after it.
    if (signal.aborted) return { status: "failed", code: "cancelled", message: "Command cancelled" };
    const status = result.status === "completed" ? "success" : result.status === "partial" ? "partial" : "failed";
    return { status, code: `room_${result.status}`, message: result.message, evidence: result };
  } catch (error) {
    return { status: "failed", code: "rooms_unavailable", message: String(error).slice(0, 400) };
  }
}

/** Subscribe before dispatch, scope all results and cancellations to one step ID. */
export const executeNative: Execute = async (step, requestId, signal, previousAppId) => {
  if (step.action === "switch_room") return switchRoom(step.room!, signal);
  // Moving from a prior step's app to another resolved target requires focus.
  // Verify this precondition before addressing a named control/window. Never
  // retarget to whichever app happens to be frontmost.
  if (step.action === "ensure_skill" && !controlTrial) return {status:"failed",code:"trial_disabled",message:"App controls trial is disabled"};
  let focusEvidence: unknown;
  if (["position_window","ensure_control","ensure_skill"].includes(step.action) && step.appId !== previousAppId) {
    const focused = await executeNative({action:"activate_app",appId:step.appId}, `${requestId}:focus`, signal);
    if (focused.status !== "success" || signal.aborted) return focused;
    focusEvidence = focused.evidence;
  }
  return new Promise<Outcome>(resolve => {
  let stop: (() => void) | undefined;
  let finished = false;
  const finish = (outcome: Outcome) => {
    if (finished) return;
    finished = true; clearTimeout(timer); signal.removeEventListener("abort", abort); stop?.(); resolve(outcome);
  };
  const cancelNative = () => { void invoke("send", { engine: "native", command: { action: "cancelNavigationWindow", requestId } }).catch(() => {}); };
  const abort = () => { cancelNative(); finish({ status: "failed", code: "cancelled", message: "Command cancelled" }); };
  const timer = setTimeout(() => { cancelNative(); finish({ status: "failed", code: "verification_timeout", message: "Action verification timed out" }); }, 12000);
  signal.addEventListener("abort", abort, { once: true });
  if (signal.aborted) { abort(); return; }
  void listen<Outcome & { requestId: string }>("navigation-result", ({ payload }) => {
    if (payload.requestId === requestId) finish({ ...payload, evidence: { ...payload, ...(focusEvidence ? { focusPrecondition: focusEvidence } : {}) } });
  }).then(async unlisten => {
    if (finished) { unlisten(); return; }
    stop = unlisten;
    try {
      if (step.action === "activate_app") {
        if (signal.aborted || finished) return;
        await invoke("open_navigation_app", { appId: step.appId });
      }
      if (signal.aborted || finished) return;
      const command = step.action === "open_link"
        ? { action: "openLink", url: step.url, requestId }
        : step.action === "open_url"
        ? { action: "openNavigationURL", url: step.url, browserId: step.browserId, layout: "none", requestId }
        : step.action === "ensure_skill"
        ? { action:"ensureRegisteredControl",bundleId:step.appId,skill:step.skill,desired:step.desired,recordingWindow:step.recordingWindow===true,trial:controlTrial,requestId }
        : step.action === "ensure_control"
        ? { action: "ensureAppControl", bundleId: step.appId, control: step.control, requestId }
        : ["close_window", "quit_app", "kill_app"].includes(step.action)
          ? { action: "manageNavigationApp", operation: step.action, bundleId: step.appId, requestId }
          : { action: "positionNavigationWindow", bundleId: step.appId, layout: step.layout || "none", displayId: step.displayId, requestId };
      await invoke("send", { engine: "native", command });
    } catch (error) {
      finish({ status: "failed", code: "native_unavailable", message: `Native action could not be verified: ${String(error).slice(0, 400)}` });
    }
  }).catch(() => finish({ status: "failed", code: "listener_unavailable", message: "Action verification is unavailable" }));
});
};
