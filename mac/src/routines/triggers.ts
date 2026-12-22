import { validRoom, type Inventory } from "./plan";

/** User-defined routine triggers: a spoken name that opens a link, names an app or names a room.
 *  Links run only as typed here; no model may supply or alter a URL. */
export type TriggerAction = { kind: "link"; url: string } | { kind: "app"; appId: string } | { kind: "room"; room: string };
export type CustomTrigger = { id: string; name: string; phrases: string[]; action: TriggerAction };
export type LinkChoice = { name: string; phrases: string[]; url: string };
const storageKey = "operator.customTriggers.v1";
const blockedSchemes = ["file", "javascript", "data", "about", "blob", "vbscript"];

export function validLink(url: unknown): url is string {
  if (typeof url !== "string" || !url || url.length > 2000 || /\s/.test(url)) return false;
  const scheme = /^([a-z][a-z0-9+.-]*):/i.exec(url)?.[1].toLowerCase();
  if (!scheme || blockedSchemes.includes(scheme)) return false;
  try { new URL(url); return true; } catch { return false; }
}
/** Phrases per trigger. */
export const maxPhrases = 50;
const validName = (s: unknown): s is string => typeof s === "string" && s.trim() === s && s.length >= 1 && s.length <= 80 && triggerKey(s).length > 0;
/** Letters and digits only: "T3 DLF", "t3-dlf" and a glued "T3DLF." say the same thing. */
export const triggerKey = (s: string) => s.normalize("NFD").replace(/\p{M}/gu, "").toLocaleLowerCase().replace(/[^\p{L}\p{N}]/gu, "");
const numberWords: Record<string, string> = { zero: "0", one: "1", two: "2", three: "3", four: "4", five: "5", six: "6", seven: "7", eight: "8", nine: "9", ten: "10" };
/** Keys for a spoken name. Whisper writes some digits as words ("T three"), so the
 *  reading with digits counts too: "T three DLF" says "T3 DLF". */
export function spokenKeys(s: string): string[] {
  const key = triggerKey(s);
  const digits = triggerKey(s.toLocaleLowerCase().replace(/\p{L}+/gu, word => numberWords[word] ?? word));
  return key === digits ? [key] : [key, digits];
}

function valid(t: unknown): t is CustomTrigger {
  const v = t as CustomTrigger;
  return !!v && typeof v.id === "string" && validName(v.name) && Array.isArray(v.phrases) && v.phrases.length <= maxPhrases && v.phrases.every(validName)
    && !!v.action && ((v.action.kind === "link" && validLink(v.action.url)) || (v.action.kind === "app" && typeof v.action.appId === "string" && /^[\w.-]{3,200}$/.test(v.action.appId))
      || (v.action.kind === "room" && validRoom(v.action.room)));
}
export function customTriggers(): CustomTrigger[] {
  try {
    const data = JSON.parse(localStorage.getItem(storageKey) || "[]");
    return Array.isArray(data) ? data.filter(valid).slice(0, 100) : [];
  } catch { return []; }
}
export function storeCustomTriggers(items: CustomTrigger[]) {
  if (items.length > 100) throw new Error("Trigger limit reached (100)");
  const bad = items.find(t => !valid(t));
  if (bad) throw new Error(`Invalid trigger “${String((bad as { name?: unknown }).name ?? "")}”: use 1–80 character names and a URL other than file:, javascript: or data:`);
  const keys = items.flatMap(t => [t.name, ...t.phrases].map(triggerKey));
  if (new Set(keys).size !== keys.length) throw new Error("Each trigger name and phrase must be unique");
  localStorage.setItem(storageKey, JSON.stringify(items));
  if (typeof window !== "undefined" && typeof window.dispatchEvent === "function") window.dispatchEvent(new Event("operator-triggers"));
}

/** App aliases join the installed app's aliases, room phrases the room's (by slug); links become a
 *  separate inventory list. A room Rooms no longer lists keeps its trigger but matches nothing. */
export function applyCustomTriggers<T extends Inventory>(inventory: T, items = customTriggers()): T {
  const apps = inventory.apps.map(app => {
    const extra = items.flatMap(t => t.action.kind === "app" && t.action.appId === app.id ? [t.name, ...t.phrases] : []);
    return extra.length ? { ...app, aliases: [...app.aliases, ...extra] } : app;
  });
  const rooms = inventory.rooms?.map(room => {
    const learned = items.flatMap(t => t.action.kind === "room" && t.action.room === room.slug ? [t.name, ...t.phrases] : []);
    return learned.length ? { ...room, learned } : room;
  });
  const links = items.flatMap(t => t.action.kind === "link" ? [{ name: t.name, phrases: t.phrases, url: t.action.url }] : []);
  return { ...inventory, apps, ...(rooms ? { rooms } : {}), links };
}

/** A whole phrase that names a link, optionally after "open". */
export function matchLink(text: string, inventory?: Inventory): LinkChoice | undefined {
  const phrase = text.trim().replace(/^(?:open|launch|go to)\s+/i, "");
  const keys = spokenKeys(phrase).filter(Boolean);
  const hits = inventory?.links?.filter(l => [l.name, ...l.phrases].some(n => spokenKeys(n).some(k => keys.includes(k)))) ?? [];
  return keys.length && hits.length === 1 ? hits[0] : undefined;
}
