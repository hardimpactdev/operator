import { validRoom, type Inventory, type Plan } from "./plan";
import type { TriggerAction } from "./triggers";

/** Calibration (Operator): the user says a room or app name ten times, with some
 *  variation; the speech worker keeps each take as a print, and a command that no rule matches goes
 *  to the closest calibrated target by sound (Model/CommandPrints.swift). */

/** Records one take in the main window: the command path's speech settings, no routing, no paste,
 *  no history; resolves with the transcript. App.tsx registers it; other windows have none. */
export type CalibrationRecorder = { record(target: string): Promise<string>; stop(): void };

/** The speech worker's closest calibrated target for a command recording, by sound. */
export type PrintMatch = { target: string; distance: number; runnerUp?: number; seconds?: number };
/** Accept a target this close (measured on the maintainer's takes with the worker's 5 s window, 2026-10-11:
 *  77 of 80 commands right, none wrong; of 20 plain words only 5 near sound-alikes, such as "Cloud",
 *  "Gone" and "Korn", came closer). */
export const printLimit = 0.28;
/** A plan for the matched target ("room-<slug>" or "app-<bundle id>"), or none when not close enough. */
export function printPlan(match: PrintMatch, inventory: Inventory): Plan | undefined {
  if (!(match.distance < printLimit)) return undefined;
  if (match.target.startsWith("room-")) {
    const room = inventory.rooms?.find(r => printFolder({ kind: "room", room: r.slug }) === match.target);
    return room && validRoom(room.name) ? { version: 1, steps: [{ action: "switch_room", room: room.name }] } : undefined;
  }
  if (match.target.startsWith("app-")) {
    const app = inventory.apps.find(a => printFolder({ kind: "app", appId: a.id }) === match.target);
    return app ? { version: 1, steps: [{ action: "activate_app", target: { kind: "app", appId: app.id } }] } : undefined;
  }
  return undefined;
}
/** A target's print folder: "room-conn" or "app-com.nckrtl.conn". */
export function printFolder(action: TriggerAction): string {
  const raw = action.kind === "room" ? `room-${action.room}` : action.kind === "app" ? `app-${action.appId}` : "link";
  return raw.replace(/[^A-Za-z0-9._-]/g, "-").replace(/^\.+/, "").slice(0, 120) || "link";
}
let recorder: CalibrationRecorder | undefined;
export function setCalibrationRecorder(value: CalibrationRecorder | undefined) {
  recorder = value;
  if (typeof window !== "undefined" && typeof window.dispatchEvent === "function") window.dispatchEvent(new Event("operator-calibration"));
}
export function calibrationRecorder() { return recorder; }

/** Takes per round (ten). Rounds add up; on the maintainer's recordings 10 takes per target
 *  found 23 of 30 commands and 20 found 77 of 80, none wrong either way. */
export const takes = 10;
/** What each take asks for: like Touch ID, a little variation covers more of how it is heard. */
export function hints(kind: TriggerAction["kind"], name: string): string[] {
  const verb = kind === "room" ? "Switch to" : "Open";
  return [`Say “${name}”`, "Again, the same way", "A bit faster", "A bit slower", `“${verb} ${name}”`,
    "Louder", "Softer", `“Go to ${name}”`, "Short and sharp", `“${name}”, the way you say it most`].slice(0, takes);
}
