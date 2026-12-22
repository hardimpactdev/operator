import { supportsSkill, requestedSkill, isControlRequest } from "./skills";
import { matchLink, spokenKeys, validLink, type LinkChoice } from "./triggers";
/** Semantic plans never contain coordinates, shell commands, or AX handles. */
export const layouts = ["left_half", "right_half", "top_half", "bottom_half", "top_left", "top_right", "bottom_left", "bottom_right", "maximize"] as const;
export type Layout = typeof layouts[number];
export type AppChoice = { id: string; name: string; aliases: string[]; version?: string };
export type RoomChoice = { slug: string; name: string; aliases: string[]; learned?: string[] };
/** A connected display in AppKit points (y grows upward), as displays.rs reports it. */
export type DisplayChoice = { id: string; name: string; contains_pointer?: boolean; primary?: boolean; builtin?: boolean; x?: number; y?: number; width?: number; height?: number };
/** `urls` are this request's spoken web address candidates (voice_urls.rs). */
export type Inventory = { controlTrial?: boolean; apps: AppChoice[]; displays: DisplayChoice[]; rooms?: RoomChoice[]; links?: LinkChoice[]; urls?: string[] };
export type Target = { kind: "app"; appId: string } | { kind: "current" } | { kind: "previous" };
export type Step =
  | { action: "activate_app"; target: Target }
  | { action: "position_window"; target: Target; layout?: Layout; displayId?: string }
  | { action: "ensure_skill"; target: Target; skill: "select_tab" | "sidebar"; desired: string }
  | { action: "ensure_control"; target: Target; control: "integrated_browser" | "terminal" }
  | { action: "close_window" | "quit_app" | "kill_app"; target: Target }
  | { action: "switch_room"; room: string }
  | { action: "open_link"; url: string }
  | { action: "open_url"; url: string; browserId?: string };
export type Plan = { version: 1 | 2; steps: Step[] };
export type ResolvedStep = Omit<Step, "target"> & { appId: string; recordingWindow?: boolean; layout?: Layout; displayId?: string; skill?: "select_tab" | "sidebar"; desired?: string; control?: "integrated_browser" | "terminal"; room?: string; url?: string; browserId?: string };
/** Display ID for "the other screen": with exactly two displays, the one the window is not on (resolved natively). */
export const otherDisplay = "other";
/** Browsers a spoken web address may name ("in Safari"); the native helper accepts the same list. */
export const browserIds = ["com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser", "com.operasoftware.Opera"];
/** An http(s) address with a dotted host and no credentials, as NavigationURL.swift checks it again. */
export function webAddress(url: unknown): url is string {
  if (typeof url !== "string" || !url || url.length > 2000 || /\s/.test(url)) return false;
  try {
    const u = new URL(url);
    return ["http:", "https:"].includes(u.protocol) && !u.username && !u.password && u.hostname.includes(".") && u.hostname.split(".").every(p => /^[a-z0-9-]+$/i.test(p) && !p.startsWith("-") && !p.endsWith("-"));
  } catch { return false; }
}
/** Rooms (a separate app) switches the Mac between projects. Operator passes the spoken room words through unchanged; Rooms owns the lookup. */
export const roomsAppId = "com.nckrtl.rooms";
export function validRoom(room: unknown): room is string {
  return typeof room === "string" && room === room.trim() && /^[\p{L}\p{N}][\p{L}\p{N} .'&-]{0,79}$/u.test(room);
}
export type Context = { appId?: string; appName?: string; pointerDisplayId?: string };

const record = (v: unknown): v is Record<string, unknown> => !!v && typeof v === "object" && !Array.isArray(v);
function keys(value: Record<string, unknown>, allowed: string[]) {
  if (Object.keys(value).some(k => !allowed.includes(k))) throw new Error("Unknown plan field");
}
export function validatePlan(value: unknown): Plan {
  if (!record(value)) throw new Error("Plan must be an object");
  keys(value, ["version", "steps"]);
  if (![1, 2].includes(value.version as number) || !Array.isArray(value.steps) || value.steps.length < 1 || value.steps.length > 6) throw new Error("Plan requires 1–6 steps and version 1 or 2");
  for (const step of value.steps) {
    if (record(step) && step.action === "switch_room") {
      keys(step, ["action", "room"]);
      if (!validRoom(step.room)) throw new Error("Invalid room name");
      continue;
    }
    if (record(step) && step.action === "open_link") {
      keys(step, ["action", "url"]);
      if (!validLink(step.url)) throw new Error("Invalid link");
      continue;
    }
    if (record(step) && step.action === "open_url") {
      keys(step, ["action", "url", "browserId"]);
      if (!webAddress(step.url) || (step.browserId !== undefined && !browserIds.includes(step.browserId as string))) throw new Error("Invalid web address or browser");
      continue;
    }
    if (!record(step) || !record(step.target)) throw new Error("Invalid step target");
    const target = step.target;
    keys(target, target.kind === "app" ? ["kind", "appId"] : ["kind"]);
    if (!["app", "current", "previous"].includes(String(target.kind))) throw new Error("Unknown target kind");
    if (target.kind === "app" && (typeof target.appId !== "string" || !/^[\w.-]{3,200}$/.test(target.appId))) throw new Error("Invalid application identifier");
    switch (step.action) {
      case "position_window":
        keys(step, ["action", "target", "layout", "displayId"]);
        // A move to another display may keep the window's size (no layout).
        if ((step.layout === undefined ? step.displayId === undefined : !layouts.includes(step.layout as Layout)) || (step.displayId !== undefined && (typeof step.displayId !== "string" || !step.displayId || step.displayId.length > 100))) throw new Error("Invalid window placement");
        break;
      case "ensure_skill":
        keys(step, ["action", "target", "skill", "desired"]);
        if (value.version !== 2 || !["select_tab", "sidebar"].includes(String(step.skill)) || typeof step.desired !== "string" || !step.desired || step.desired.length > 80) throw new Error("Invalid registered skill");
        break;
      case "ensure_control":
        keys(step, ["action", "target", "control"]);
        if (!["integrated_browser", "terminal"].includes(String(step.control))) throw new Error("Unsupported control");
        break;
      case "activate_app": case "close_window": case "quit_app": case "kill_app":
        keys(step, ["action", "target"]); break;
      default: throw new Error("Unsupported action");
    }
  }
  return structuredClone(value) as Plan;
}

/** Resolve the whole plan before any side effect; current never follows focus. */
export function resolvePlan(value: unknown, inventory: Inventory, context: Context): ResolvedStep[] {
  const plan = validatePlan(value);
  let previous: string | undefined;
  return plan.steps.map(step => {
    if (step.action === "switch_room") {
      // A room switch changes which apps and windows are in front: nothing after it may mean "it".
      previous = undefined;
      return { action: step.action, room: step.room, appId: roomsAppId };
    }
    if (step.action === "open_link") {
      // Only links the user entered as custom triggers run; a stored or planned URL must still be one of them.
      if (!inventory.links?.some(l => l.url === step.url)) throw new Error("Link is not one of your custom triggers");
      previous = undefined;
      return { action: step.action, url: step.url, appId: "" };
    }
    if (step.action === "open_url") {
      if (step.browserId && !inventory.apps.some(a => a.id === step.browserId)) throw new Error("That browser is not installed");
      previous = undefined;
      return { action: step.action, url: step.url, ...(step.browserId ? { browserId: step.browserId } : {}), appId: step.browserId ?? "" };
    }
    const appId = step.target.kind === "app" ? step.target.appId : step.target.kind === "current" ? context.appId : previous;
    // The recording-start app counts even when it is not installed in a scanned folder (a dev build
    // such as Conn (Dev)): it was running and in front when the recording started.
    if (!appId || appId.startsWith("com.nckrtl.operator") || (appId !== context.appId && !inventory.apps.some(a => a.id === appId))) throw new Error("Application target is missing or unavailable");
    if (step.action === "ensure_skill" && (!inventory.controlTrial || !supportsSkill(appId, step.skill, step.desired))) throw new Error("Control trial is disabled or this desired state has no verified adapter");
    if (step.action === "ensure_control" && !["com.nckrtl.conn", "com.t3tools.t3code"].includes(appId)) throw new Error("This app has no verified control adapter yet");
    const { target: _, ...fields } = step;
    const result: ResolvedStep = { ...fields, appId };
    if (step.action === "ensure_skill" && step.target.kind === "current") result.recordingWindow = true;
    if (step.action === "position_window") {
      const displayId = step.displayId ?? context.pointerDisplayId ?? inventory.displays.find(d => d.contains_pointer)?.id;
      if (!displayId || (displayId === otherDisplay ? inventory.displays.length !== 2 : !inventory.displays.some(d => d.id === displayId))) throw new Error("Requested display is unavailable");
      result.displayId = displayId;
    }
    previous = appId;
    return result;
  });
}

export function normalized(text: string) { return text.trim().toLocaleLowerCase().replace(/[.!?]+$/, "").replace(/\s+/g, " "); }
function appTarget(text: string, inventory: Inventory): Target | undefined {
  const phrase = normalized(text).replace(/^the /, "").replace(/ application$/, "");
  if (["it", "its", "that app"].includes(phrase)) return { kind: "previous" };
  if (["this", "this app", "current app", "current window", "this window", "window", "app"].includes(phrase)) return { kind: "current" };
  const exact = inventory.apps.filter(a => normalized(a.name) === phrase);
  // Derive shorthand from whole words in the installed name, never substrings.
  // Keep ambiguity across derived names and existing aliases; exact names win.
  const words = phrase.split(" ");
  const shorthand = words.every(w => /^[\p{L}\p{N}]+$/u.test(w)) && phrase.length >= 2
    ? inventory.apps.filter(a => {
      const name = normalized(a.name.replace(/\s*\(.*?\)$/, "")).split(/[^\p{L}\p{N}]+/u);
      return name.some((_, i) => words.every((word, j) => name[i + j] === word));
    }) : [];
  // Names and aliases compare letters and digits, with spoken number words as digits:
  // "T three", "D3 code" and "t3-code" all name the alias "T3 Code".
  const spoken = spokenKeys(phrase).filter(k => k.length >= 2);
  const named = (alias: string) => spokenKeys(alias).some(k => spoken.includes(k));
  const candidates = exact.length ? exact : inventory.apps.filter(a => shorthand.includes(a) || [a.name.replace(/\s*\(.*?\)$/, ""), ...a.aliases].some(named));
  return candidates.length === 1 ? { kind: "app", appId: candidates[0].id } : undefined;
}
const direction: Record<string, Layout> = { left: "left_half", right: "right_half", top: "top_half", bottom: "bottom_half", "top left": "top_left", "top right": "top_right", "bottom left": "bottom_left", "bottom right": "bottom_right", "full screen": "maximize", maximize: "maximize" };
/** "Top-right", "fullscreen" and "maximized" name the same layouts as "top right", "full screen" and "maximize". */
const layoutOf = (word: string): Layout => direction[word.replace(/[-‐‑–]/g, " ").replace(/^fullscreen$/, "full screen").replace(/^maximi[sz]ed?$/, "maximize")];
const dash = "[-‐‑– ]";
const sides = `(?:top|bottom)${dash}(?:left|right)|left|right|top|bottom|full${dash}?screen|maximi[sz]ed?`;
// Exact layout-only commands belong to explicit routine mode, never prose matching.
function shortLayout(text: string): Layout | undefined {
  const phrase = normalized(text).replace(/[-‐‑–]/g, " ").replace(/\s+/g, " ");
  const match = /^(left|right|top|bottom|top left|top right|bottom left|bottom right)(?: half| corner)?$|^(full ?screen|maximi[sz]ed?)$/.exec(phrase);
  return match ? layoutOf(match[1] ?? match[2]) : undefined;
}
const tokens = (s: string) => s.normalize("NFD").replace(/\p{M}/gu, "").toLocaleLowerCase().split(/[^\p{L}\p{N}]+/u).filter(Boolean);
/** A display lying wholly on one side of every other display. */
function arranged(side: string, displays: DisplayChoice[]): string | undefined {
  const box = (d: DisplayChoice) => d.x === undefined || d.y === undefined || d.width === undefined || d.height === undefined ? undefined : { left: d.x, right: d.x + d.width, bottom: d.y, top: d.y + d.height };
  if (displays.length < 2 || displays.some(d => !box(d))) return undefined;
  const beyond = (a: DisplayChoice, b: DisplayChoice) => {
    const [p, q] = [box(a)!, box(b)!];
    return side === "left" ? p.right <= q.left : side === "right" ? p.left >= q.right : ["upper", "top"].includes(side) ? p.bottom >= q.top : p.top <= q.bottom;
  };
  const hits = displays.filter(d => displays.every(o => o === d || beyond(d, o)));
  return hits.length === 1 ? hits[0].id : undefined;
}
/** Words that name exactly one connected display. No display names are built in: the words
 *  must be whole words of a connected display's name ("Studio", "XDR", "Dell", "LG"),
 *  or refer to the built-in, main, external or other display, or to one side of the arrangement. */
function displayTarget(words: string, inventory: Inventory): string | undefined {
  const displays = inventory.displays;
  const phrase = normalized(words).replace(/[-‐‑–]/g, " ").replace(/\s+/g, " ").replace(/^(?:the|my) /, "");
  const one = (list: DisplayChoice[]) => list.length === 1 ? list[0].id : undefined;
  const noun = "(?: screen| display| monitor)?";
  if (new RegExp(`^(?:laptop|built ?in|internal|macbook(?: pro| air)?)${noun}$`).test(phrase)) return one(displays.filter(d => d.builtin === true));
  if (new RegExp(`^(?:main|primary)${noun}$`).test(phrase)) return one(displays.filter(d => d.primary === true));
  if (new RegExp(`^external${noun}$`).test(phrase)) return one(displays.filter(d => d.builtin === false));
  if (/^other (?:screen|display|monitor|one)$/.test(phrase)) return displays.length === 2 ? otherDisplay : undefined;
  const side = /^(left|right|upper|top|lower|bottom)(?: hand)?(?: side)? (?:screen|display|monitor)$/.exec(phrase);
  if (side) return arranged(side[1], displays);
  const said = tokens(phrase).filter(w => !["screen", "display", "monitor"].includes(w));
  return said.length ? one(displays.filter(d => said.every(w => tokens(d.name).includes(w)))) : undefined;
}
type Placement = { layout?: Layout; displayId?: string };
const placementTail = new RegExp(`^(?:(?:on|to|in|at|into) (?:the )?|align${dash}+(?:to )?(?:the )?)?(${sides})(?: half| corner| side)?(?: of (?:the )?screen)?(?: (?:on|to|at|onto) (.+))?$`);
/** "on the left", "top right", "full screen on the XDR", "to the other screen". */
function placement(text: string, inventory: Inventory): Placement | undefined {
  const m = placementTail.exec(text);
  if (m) {
    if (m[2] === undefined) return { layout: layoutOf(m[1]) };
    const displayId = displayTarget(m[2], inventory);
    return displayId ? { layout: layoutOf(m[1]), displayId } : undefined;
  }
  const move = /^(?:on|to|onto|at) (.+)$/.exec(text);
  const displayId = move ? displayTarget(move[1], inventory) : undefined;
  return displayId ? { displayId } : undefined;
}
/** "<app> <placement>": "T3 left", "Chrome top right", "T three on the Studio". */
function appPlacement(text: string, inventory: Inventory): Placement & { target: Target } | undefined {
  for (let i = text.indexOf(" "); i > 0; i = text.indexOf(" ", i + 1)) {
    const place = placement(text.slice(i + 1), inventory);
    const target = place && appTarget(text.slice(0, i), inventory);
    if (place && target) return { target, ...place };
  }
  return undefined;
}
/** Opening a named app first and then placing "it" keeps the placement on that app. */
function placed({ target, layout, displayId }: Placement & { target: Target }, open: boolean): Step[] {
  const position: Step = { action: "position_window", target: open ? { kind: "previous" } : target, ...(layout ? { layout } : {}), ...(displayId ? { displayId } : {}) };
  return open ? [{ action: "activate_app", target }, position] : [position];
}
/** "open github dot com", "go to example.com in Safari": only the request's sole candidate, spoken whole. */
function webRequest(text: string, inventory: Inventory): Step[] | undefined {
  const url = inventory.urls?.length === 1 ? inventory.urls[0] : undefined;
  if (!url || !webAddress(url)) return undefined;
  let rest = text, browserId: string | undefined;
  const at = rest.lastIndexOf(" in ");
  const browser = at > 0 ? appTarget(rest.slice(at + 4).replace(/ browser$/, ""), inventory) : undefined;
  if (browser?.kind === "app" && browserIds.includes(browser.appId)) { browserId = browser.appId; rest = rest.slice(0, at); }
  const address = rest.replace(/^(?:open|go to|visit|navigate to|browse to) /, "").replace(/\s+(?:dot|punt)\s+/g, ".").replace(/\s+/g, "").replace(/^https?:\/\//, "").replace(/\/$/, "");
  const candidate = url.replace(/^https?:\/\//, "").replace(/\/$/, "").toLocaleLowerCase();
  // Whisper can fuse the verb into the address: "OpenGoogle.com".
  if (address !== candidate && address !== `open${candidate}`) return undefined;
  return [{ action: "open_url", url, ...(browserId ? { browserId } : {}) }];
}
/** Rooms' own lookup key: case and diacritics folded, letters and digits only. */
const roomKey = (s: string) => s.normalize("NFD").replace(/\p{M}/gu, "").toLocaleLowerCase().replace(/[^\p{L}\p{N}]/gu, "");
/** The one room that words name: its slug, name or alias, or a phrase you linked to it ("learned"). */
function matchedRoom(words: string, inventory?: Inventory) {
  const key = roomKey(words);
  const names = (r: RoomChoice) => [r.slug, r.name, ...r.aliases];
  const hits = key ? inventory?.rooms?.filter(r => [...names(r), ...(r.learned ?? [])].some(n => roomKey(n) === key)) ?? [] : [];
  return hits.length === 1 ? { room: hits[0], learned: !names(hits[0]).some(n => roomKey(n) === key) } : undefined;
}
function knownRoom(words: string, inventory?: Inventory) { return !!matchedRoom(words, inventory); }
/** What Rooms gets: the spoken words, or the room's name when only Operator knows the words (a linked phrase). */
function roomWords(words: string, inventory?: Inventory) {
  const match = matchedRoom(words, inventory);
  return match?.learned ? match.room.name : words;
}
// A verb in front of a room: "switch to", "go to", "back to", "enter". "Open" and "show" count only with the word "room".
const roomVerb = /^(?:(?:switch|go|change|back)(?: over)?(?: to| into)?|enter|(open|show)),? /;
// With the word "room", any name goes to Rooms: "room dlf", "switch to room dlf", "open the dlf room".
// Without it, the words must name a known room: "orbit", "switch orbit", "go to the orbit".
function roomClause(text: string, inventory?: Inventory): string | undefined {
  const verb = roomVerb.exec(text), appVerb = !!verb?.[1];
  const rest = text.slice(verb?.[0].length ?? 0).replace(/^(?:the |my )/, "");
  const known = (name: string) => validRoom(name) && knownRoom(name, inventory);
  const roomWord = rest.startsWith("room ") || rest.endsWith(" room");
  // A known room first, so "switch to the war room" finds a room called War Room.
  const whole = (appVerb && !roomWord ? [text] : [text, rest]).find(known);
  if (whole) return roomWords(whole, inventory);
  const named = rest.startsWith("room ") ? rest.slice(5).replace(/^(?:the |my )/, "").trim() : verb && rest.endsWith(" room") ? rest.slice(0, -5) : undefined;
  // "room dlf and open T3" is two steps, unless the whole phrase names a known room.
  if (named && validRoom(named) && (!/\b(?:and|then)\b|,/.test(named) || knownRoom(named, inventory))) return roomWords(named, inventory);
  const short = rest.replace(/ room$/, "");
  return !appVerb && known(short) ? roomWords(short, inventory) : undefined;
}
export function isRoomRequest(text: string, inventory?: Inventory) { return !!roomClause(normalized(text), inventory); }
function parseClause(text: string, inventory: Inventory, hasPrevious: boolean): Step[] | undefined {
  const link = matchLink(text, inventory);
  if (link) return [{ action: "open_link", url: link.url }];
  const room = roomClause(text, inventory);
  if (room) return [{ action: "switch_room", room }];
  const current: Target = { kind: hasPrevious ? "previous" : "current" };
  const layout = shortLayout(text);
  if (layout) return [{ action: "position_window", target: current, layout }];
  if(inventory.controlTrial) {
    const requested=requestedSkill(text);
    if(requested) return [{action:"ensure_skill",target:current,skill:requested.skill,desired:requested.desired}];
  }
  // Full-string matches protect ordinary prose and AND inside application names.
  let m = /^(?:open|show)(?: (its|the|this app's))? (integrated browser|browser|terminal)(?: (?:in|of) (.+))?$/.exec(text);
  if (m) {
    const target = m[3] ? appTarget(m[3], inventory) : m[1] === "its" ? { kind: "previous" } as Target : current;
    return target ? [{ action: "ensure_control", target, control: m[2] === "terminal" ? "terminal" : "integrated_browser" }] : undefined;
  }
  m = /^(?:open|launch|activate|focus) (.+)$/.exec(text);
  if (m) {
    const target = appTarget(m[1], inventory);
    if (target) return [{ action: "activate_app", target }];
    const place = appPlacement(m[1], inventory);
    if (place) return placed(place, true);
  }
  m = /^(?:move|put|position|align|make)(?: (.+?))? (?:to |on |in )?(?:the )?(left|right|top|bottom|top left|top right|bottom left|bottom right|full screen|fullscreen|maximized)(?: half| corner)?(?: of (?:the )?screen)?$/.exec(text);
  if (m) {
    const target = m[1] ? appTarget(m[1], inventory) : current;
    return target ? [{ action: "position_window", target, layout: layoutOf(m[2]) }] : undefined;
  }
  m = /^(?:move|put|position|send) (.+)$/.exec(text);
  if (m) {
    const place = appPlacement(m[1], inventory);
    if (place) return placed(place, false);
    const where = placement(m[1], inventory);
    if (where) return placed({ target: current, ...where }, false);
  }
  m = /^(?:maximi[sz]e|full ?screen) (.+)$/.exec(text);
  const full = m ? appTarget(m[1], inventory) : undefined;
  if (full) return placed({ target: full, layout: "maximize" }, full.kind === "app");
  // Bare verbs act on the recording-start app; "window" means its focused window.
  m = /^(close|quit|kill|force[- ]?quit)(?: (?:the |this )?(.+?))?(?: window)?$/.exec(text);
  if (m) {
    const target = m[2] ? appTarget(m[2], inventory) : current;
    return target ? [{ action: m[1] === "close" ? "close_window" : m[1] === "quit" ? "quit_app" : "kill_app", target }] : undefined;
  }
  const place = appPlacement(text, inventory);
  if (place) return placed(place, place.target.kind === "app");
  return webRequest(text, inventory);
}

/** Conservative grammar baseline. Unknown language is a planner request, not a partial plan. */
export function parseLocal(text: string, inventory: Inventory): Plan | undefined {
  const phrase = normalized(text);
  if (!phrase || phrase.length > 1200) return undefined;
  function parse(rest: string, previous: boolean, depth: number): Step[] | undefined {
    if (depth > 3) return undefined;
    const whole = parseClause(rest, inventory, previous);
    if (whole) return whole;
    for (const match of rest.matchAll(/,?\s+(?:and then|and|then)\s+|,\s*(?:then\s+)?/g)) {
      const left = parseClause(rest.slice(0, match.index), inventory, previous);
      if (!left) continue;
      const right = parse(rest.slice(match.index! + match[0].length), true, depth + 1);
      if (right) return [...left, ...right];
    }
    return undefined;
  }
  // Your own trigger names win over rooms and apps with the same name.
  const link = matchLink(phrase, inventory);
  if (link) return { version: 1, steps: [{ action: "open_link", url: link.url }] };
  // A room name ("orbit", "switch to orbit") is a room switch, even when an app has the same name ("open Orbit" opens the app).
  const bareRoom = knownRoom(phrase, inventory) && validRoom(phrase) ? roomWords(phrase, inventory) : undefined;
  if (bareRoom) return { version: 1, steps: [{ action: "switch_room", room: bareRoom }] };
  const namedApp = appTarget(phrase, inventory);
  if (namedApp?.kind === "app") return {version:1,steps:[{action:"activate_app",target:namedApp}]};
  const steps = parse(phrase, false, 1);
  return steps && steps.length <= 6 ? validatePlan({ version: steps.some(s=>s.action==="ensure_skill") ? 2 : 1, steps }) : undefined;
}

export function isCompoundOrControl(text: string, controlTrial = false) {
  return !!shortLayout(text) || isRoomRequest(text) || /\balign[- ]+(?:left|right|top|bottom)\b/i.test(text) || (controlTrial && isControlRequest(text)) || /\b(and|then|integrated browser|terminal)\b|,/.test(normalized(text));
}
