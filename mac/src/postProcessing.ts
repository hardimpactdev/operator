import { modelSize } from "./models";

/** Post-processing: Qwen3.5 4B in the speech worker decides Dictionary proposals (no setting,
 * The maintainer); "none" on Macs with less than 16 GB (src/defaults.ts). */
export type PostProcessing = "none" | "qwen35-4b";

/** Sizes come from the pinned model list (whisper/Resources/models.json). */
export const postProcessingChoices: { id: PostProcessing; label: string; name: string; size: string }[] = [
  { id: "none", label: "None", name: "", size: "" },
  { id: "qwen35-4b", label: "Qwen3.5 4B", name: "Qwen3.5 4B", size: modelSize("qwen35-4b") },
];

/** Models offered before (Qwen3.5 2B, Qwen3 4B until 2026-10-01; Operator's S1-mini until
 * 2026-10-03): transcripts they cleaned keep their names. */
const retiredNames: Record<string, string> = { "qwen-2b": "Qwen3.5 2B", "qwen-4b": "Qwen3 4B Instruct", "s1-mini": "S1-mini" };

/** The model's full name for a stored key ("qwen35-4b" → "Qwen3.5 4B"); unknown keys stay as they are. */
export function cleanupModelName(id: string) {
  return postProcessingChoices.find(choice => choice.id === id)?.name || retiredNames[id] || id;
}

/** The speech worker's cleanup model, as its events report it. */
export type CleanupState = { model: string; state: "downloading" | "loading" | "ready" | "error"; percent?: number; message?: string };
/** Dictations since launch, by what post-processing did (counts only; /status shows them).
 * `alternativesOffered`: dictations where the model got Whisper's alternatives; `alternativesApplied`:
 * dictations whose text uses at least one. */
export type CleanupCounts = { cleaned: number; keptOriginal: number; timedOut: number; unchanged: number; alternativesOffered: number; alternativesApplied: number };
export const noCleanupCounts: CleanupCounts = { cleaned: 0, keptOriginal: 0, timedOut: 0, unchanged: 0, alternativesOffered: 0, alternativesApplied: 0 };

/** Whisper's alternatives in a result: those offered to the model and those the text uses. */
export type CleanupAlternatives = { offered?: { heard: string; options: string[] }[]; applied?: AppliedAlternative[] };
/** One of Whisper's alternatives the cleaned text uses: Whisper wrote `heard`, the text has `chosen`. */
export type AppliedAlternative = { heard: string; chosen: string };

/** `postProcessing` in GET /status: the setting, the model state and counts, never text. */
export function postProcessingStatus(setting: PostProcessing, state: CleanupState | undefined, counts: CleanupCounts) {
  return { model: setting, state: setting === "none" ? "off" : state?.model === setting ? state.state : "loading", ...counts };
}

/** What post-processing did to a stored transcript: the model, the outcome, the model's time for
 * the whole dictation and the part of it after the stop, the transcript before the model when it
 * changed the text, and Whisper's alternatives it used. Older runs have only the model and the
 * original. */
export type RunCleanup = { model: string; status?: string; seconds?: number; stopSeconds?: number; original?: string; alternatives?: AppliedAlternative[];
  /** the outcome of the text cleaned after the stop, when the dictation had parts. */
  stopStatus?: string;
  /** the edits the model made (whisper Text/EditMap.swift); global ones apply to the whole dictation. */
  edits?: CleanupEdit[];
  /** what Qwen decided for each Dictionary proposal (whisper Text/TermDecision.swift), replaced or kept. */
  decisions?: CleanupDecision[] };

/** One Dictionary proposal Qwen decided: `chosen` replaced `heard`; without it, `heard` was kept. */
export type CleanupDecision = { heard: string; chosen?: string };

/** One edit by the cleanup model: `from` became `to`, everywhere (global: a name or
 * Dictionary term) or in one place (local). */
export type CleanupEdit = { from: string; to: string; scope?: "global" | "local" };

/** The tooltip lines for a run's post-processing, for judging each model's speed. */
export function cleanupLines(cleanup: RunCleanup) {
  const name = cleanupModelName(cleanup.model);
  const status = cleanup.status ?? (cleanup.original !== undefined ? "cleaned" : "");
  const changed = status === "cleaned" || (status === "timeout" && cleanup.original !== undefined);
  const outcome = {
    cleaned: `Cleaned up (${name})`,
    unchanged: `Checked by ${name}, no changes`,
    kept: `Original kept (${name} changed too much)`,
    timeout: `${name} timed out`,
  }[status] ?? `Post-processing (${name})`;
  const time = (s: number) => `${s.toFixed(2)} s`;
  const { seconds, stopSeconds } = cleanup;
  const timing = typeof seconds !== "number" ? ""
    : typeof stopSeconds !== "number" ? ` · ${time(seconds)}`
    : Math.abs(seconds - stopSeconds) < 0.005 ? ` · ${time(stopSeconds)} after stop`
    : ` · ${time(seconds)}, ${time(stopSeconds)} after stop`;
  const used = changed && cleanup.alternatives?.length
    ? [`Whisper's alternative: ${cleanup.alternatives.map(a => `${a.chosen} (Whisper: ${a.heard})`).join(", ")}`] : [];
  // Runs from Operator before 2026-10-02 (a 0.5 s limit after the stop; there is no limit now): the
  // last part ran out of time while earlier parts were cleaned.
  const stop = cleanup.stopStatus === "timeout" && status !== "timeout"
    ? [`Last part not cleaned (${name} took too long after the stop)`] : [];
  // Qwen's decisions, e.g. "Qwen: D3 code → T3 Code, kept Gwen", or (runs before
  // decisions) the model's edits, e.g. "Qwen: Gwen → Qwen, orbit → Orbit".
  const label = /^qwen/.test(cleanup.model) ? "Qwen" : name;
  const edits = cleanup.decisions?.length ? [`${label}: ${cleanup.decisions.map(d => d.chosen !== undefined ? `${d.heard} → ${d.chosen}` : `kept ${d.heard}`).join(", ")}`]
    : changed && cleanup.edits?.length ? [`${label}: ${cleanup.edits.map(e => `${e.from} → ${e.to || "(removed)"}`).join(", ")}`] : [];
  return [outcome + timing, ...stop, ...used, ...edits, ...(changed && cleanup.original !== undefined ? [`Original: ${cleanup.original}`] : [])];
}

/** The run's record of a result's post-processing: every outcome where the model ran. */
export function runCleanup(cleanup?: { model?: string; status?: string; seconds?: number; stopSeconds?: number; original?: string; alternatives?: CleanupAlternatives; stopStatus?: string; edits?: CleanupEdit[]; decisions?: CleanupDecision[] }): RunCleanup | undefined {
  if (!cleanup?.model || !["cleaned", "unchanged", "kept", "timeout"].includes(cleanup.status ?? "")) return undefined;
  if (cleanup.status === "cleaned" && typeof cleanup.original !== "string") return undefined;
  const changed = cleanup.status === "cleaned" || (cleanup.status === "timeout" && typeof cleanup.original === "string");
  return {
    model: cleanup.model,
    status: cleanup.status,
    ...(typeof cleanup.seconds === "number" ? { seconds: cleanup.seconds } : {}),
    ...(typeof cleanup.stopSeconds === "number" ? { stopSeconds: cleanup.stopSeconds } : {}),
    ...(changed ? { original: cleanup.original } : {}),
    ...(typeof cleanup.stopStatus === "string" ? { stopStatus: cleanup.stopStatus } : {}),
    ...(changed && Array.isArray(cleanup.edits) && cleanup.edits.length
      ? { edits: cleanup.edits.filter(e => typeof e?.from === "string" && typeof e?.to === "string")
          .map(({ from, to, scope }) => ({ from, to, ...(scope === "global" || scope === "local" ? { scope } : {}) })) } : {}),
    ...(Array.isArray(cleanup.decisions) && cleanup.decisions.length
      ? { decisions: cleanup.decisions.filter(d => typeof d?.heard === "string")
          .map(({ heard, chosen }) => ({ heard, ...(typeof chosen === "string" ? { chosen } : {}) })) } : {}),
    ...(changed && cleanup.alternatives?.applied?.length
      ? { alternatives: cleanup.alternatives.applied.map(({ heard, chosen }) => ({ heard, chosen })) } : {}),
  };
}

/** The counts a result adds: whether Whisper's alternatives were offered, and used. */
export function alternativeCounts(cleanup?: { status?: string; alternatives?: CleanupAlternatives }) {
  return {
    offered: !!cleanup?.alternatives?.offered?.length,
    applied: ["cleaned", "timeout"].includes(cleanup?.status ?? "") && !!cleanup?.alternatives?.applied?.length,
  };
}
