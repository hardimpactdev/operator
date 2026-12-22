import { isTauri } from "@tauri-apps/api/core";
import { emit } from "@tauri-apps/api/event";
import { languageName } from "./languages";
import type { RunCleanup } from "./postProcessing";
import type { RunServer } from "./server";

/** A stored transcript (`operator.runs`). Older runs may also carry fields nothing reads any more
 *  (`audioPath`, `vocabulary`, `runtime` from the Python worker); they stay as stored. */
export type Run = {
  id: string;
  mode?: "dictation" | "routine";
  model: string;
  text: string;
  seconds: number;
  duration: number;
  language: string;
  created: string;
  /** Where the words went: the app focused when recording started, and a browser page title. */
  appId?: string;
  appName?: string;
  place?: string;
  /** "pasted" means the paste shortcut was sent; "not_pasted" means it was skipped and only copied. */
  delivery?: "pasted" | "copied" | "not_pasted";
  /** Set when post-processing ran: the model ("qwen35-4b"), the outcome and its times, and the
   *  transcript before it when the text changed (older runs: model and original only). */
  cleanup?: RunCleanup;
  /** Operator: Dictionary term fix replacements ("Larival" → "Laravel"). */
  termFix?: { heard: string; term: string }[];
  /** Operator: the language the speech model transcribed in, and how it was chosen. */
  route?: SpeechRoute;
  /** Operator with an Operator server: where the model calls ran. */
  server?: RunServer;
};
/** Operator: the language a dictation was transcribed in and how it was chosen
 *  (whisper/…/Text/SpeechRoute.swift). */
export type SpeechRoute = {
  /** Runs from before 2026-10-02 (the Automatic speech model) say "automatic". */
  mode?: "automatic";
  /** The speech model that transcribed (the selected one). */
  model: string;
  /** The language it transcribed in ("auto": nothing to detect, no speech). */
  language: string;
  /** In doubt (no sure detection by the stop): "previous", the previous dictation's language;
   *  "default", English (no earlier dictation). */
  source: "fixed" | "live" | "pause" | "stop" | "previous" | "default";
  /** The selected detector (Settings → Language detection) when it chose the language. */
  detector?: string;
  /** The deciding detection: its language and probability among the speech model's languages,
   *  its raw top language and that one's probability, and the raw probability of the speech
   *  model's languages together (`mass`). */
  detected?: string;
  probability?: number;
  raw?: string;
  rawProbability?: number;
  mass?: number;
  audioSeconds?: number;
  speechSeconds?: number;
  detectSeconds?: number;
  /** Every language detection of the dictation, in order. */
  attempts?: SpeechRouteAttempt[];
};
export type SpeechRouteAttempt = {
  source: "live" | "pause" | "stop";
  speechSeconds: number;
  audioSeconds: number;
  language: string | null;
  probability: number;
  second?: string | null;
  raw?: string | null;
  rawProbability?: number;
  mass?: number;
  detectSeconds: number;
  detector?: string;
};

export const words = (text: string) => text.trim().split(/\s+/).filter(Boolean).length;
/** A language worth pointing out: anything other than English or an unknown setting. */
export function languageLabel(code?: unknown) {
  if (typeof code !== "string" || !code || ["auto", "en", "english"].includes(code.toLowerCase())) return undefined;
  return languageName(code);
}

export const HISTORY_LIMIT = 100;

function read<T>(key: string, fallback: T): T {
  try {
    return JSON.parse(localStorage.getItem(key) || "null") ?? fallback;
  } catch {
    return fallback;
  }
}

export function savedRuns(): Run[] {
  const runs = read<unknown[]>("operator.runs", []);
  return runs
    .filter((run): run is Run => {
      if (!run || typeof run !== "object") return false;
      const item = run as Partial<Run>;
      return typeof item.id === "string" && typeof item.text === "string" && item.text.trim().length > 0;
    })
    .slice(0, HISTORY_LIMIT);
}

export function storeRuns(runs: Run[]) {
  const kept = runs.filter((run) => run.text.trim()).slice(0, HISTORY_LIMIT);
  localStorage.setItem("operator.runs", JSON.stringify(kept));
  if (isTauri()) void emit("transcripts", kept);
  return kept;
}

export function when(iso: string) {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  const time = date.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
  const start = new Date();
  start.setHours(0, 0, 0, 0);
  const day = new Date(date);
  day.setHours(0, 0, 0, 0);
  const diff = Math.round((start.getTime() - day.getTime()) / 86400000);
  if (diff === 0) return time;
  if (diff === 1) return `Yesterday, ${time}`;
  return `${date.toLocaleDateString([], { month: "short", day: "numeric" })}, ${time}`;
}

/** "Today", "Yesterday", weekday within a week, else a short date: headers for grouped lists. */
export function dayLabel(iso: string) {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "Earlier";
  const start = new Date(); start.setHours(0, 0, 0, 0);
  const day = new Date(date); day.setHours(0, 0, 0, 0);
  const diff = Math.round((start.getTime() - day.getTime()) / 86400000);
  if (diff === 0) return "Today";
  if (diff === 1) return "Yesterday";
  if (diff < 7) return date.toLocaleDateString([], { weekday: "long" });
  return date.toLocaleDateString([], { month: "long", day: "numeric", ...(date.getFullYear() !== new Date().getFullYear() ? { year: "numeric" } : {}) });
}
export function clock(iso: string) {
  const date = new Date(iso);
  return Number.isNaN(date.getTime()) ? "" : date.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
}
/** Consecutive items that share a day label. */
export function byDay<T extends { created: string }>(items: T[]): [string, T[]][] {
  const groups: [string, T[]][] = [];
  for (const item of items) {
    const label = dayLabel(item.created);
    if (groups.at(-1)?.[0] === label) groups.at(-1)![1].push(item); else groups.push([label, [item]]);
  }
  return groups;
}
