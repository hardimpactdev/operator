import registry from "./skills.json";
import { applyCustomTriggers } from "./triggers";
import type { Inventory } from "./plan";
export const skillVersion = registry.version;
export function supportsSkill(appId: string, skill: string, desired: string): boolean {
  const apps = registry.apps as Record<string, Record<string, string[]>>;
  return apps[appId]?.[skill]?.includes(desired) === true;
}
/** Settings → Commands no longer offers the online planner or the App controls trial (*  2026-10-03, "for now"): both stay off, whatever an older build stored in `operator.routinePlanner`
 *  and `operator.controlTrial`. Their code stays for a later return. */
export const onlinePlanner = false;
export const controlTrial = false;
/** Every routine inventory passes through here: adds the trial flag and your custom triggers. */
export function withTrial<T extends Inventory>(inventory: T): T & { controlTrial: boolean } {
  return {...applyCustomTriggers(inventory), controlTrial};
}

/** Semantic state names come from the shared registry, never cached AX handles. */
export function requestedSkill(text: string): {skill:"select_tab"|"sidebar";desired:string} | undefined {
  const phrase=text.trim().replace(/[.!?]+$/, "").toLocaleLowerCase();
  const sidebar=/^(show|hide) (?:the |its )?sidebar$/.exec(phrase);
  if(sidebar) return {skill:"sidebar",desired:["hide","close"].includes(sidebar[1])?"hidden":"visible"};
  const match=/^(select|click|show|switch to|go to) (?:the )?(.+?)(?: tab)?$/.exec(phrase);
  if(!match) return undefined;
  const labels=[...new Set(Object.values(registry.apps).flatMap(app=>(app as Record<string,string[]>).select_tab||[]))];
  const desired=labels.find(label=>label.toLocaleLowerCase()===match[2]);
  return desired ? {skill:"select_tab",desired} : undefined;
}
export function skillApps(skill: string, desired: string): string[] {
  return Object.keys(registry.apps).filter(app=>supportsSkill(app,skill,desired));
}

/** These are routing hints, not authorization to click a predicted control. */
export function isControlRequest(text: string): boolean {
  return /^(?:please\s+)?(?:select|click|switch to)\b|^(?:show|hide) (?:the |its )?sidebar[.!?]*$/i.test(text.trim());
}
