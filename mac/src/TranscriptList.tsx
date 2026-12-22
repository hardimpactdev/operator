import { Fragment, memo, type ReactNode } from "react";
import { AppIcon } from "./routines/AppIcon";
import { byDay, clock, languageLabel, words, type Run } from "./transcripts";
import { languageName } from "./languages";
import { cleanupLines } from "./postProcessing";
import { detectorName, modelName, models } from "./models";
import { CopyGlyph, useCopied } from "./ui";
import { serverLine } from "./server";

/** Marks case-insensitive matches of the search query. */
function highlight(text: string, query: string): ReactNode {
  if (!query) return text;
  const parts = text.split(new RegExp(`(${query.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")})`, "ig"));
  return parts.map((part, i) => i % 2 ? <mark key={i}>{part}</mark> : <Fragment key={i}>{part}</Fragment>);
}
function details(run: Run) {
  // Stored runs are only checked for id and text: anything else may be missing or of an older shape.
  const { duration, seconds } = run as { duration?: unknown; seconds?: unknown };
  const spoken = typeof duration === "number" && duration ? `${duration < 60 ? `${duration.toFixed(1)} s` : `${Math.floor(duration / 60)} min ${Math.round(duration % 60)} s`} of speech` : "";
  const took = typeof seconds === "number" && seconds ? `written in ${seconds < 1 ? `${Math.round(seconds * 1000)} ms` : `${seconds.toFixed(1)} s`}` : "";
  // An older run's speech model when it is not today's (Cohere Transcribe).
  const engine = run.model && run.model !== models[0].id ? modelName(run.model) : "";
  const line = [`${words(run.text)} words`, spoken, took, run.route ? "" : engine].filter(Boolean).join(" · ");
  // Operator: the language and how it was chosen.
  const route = run.route ? [routeLine(run)] : [];
  const server = run.server && serverLine(run.server) ? [serverLine(run.server)] : [];
  const fixes = run.termFix?.length ? [`Dictionary fix: ${run.termFix.map(f => `${f.term} (heard: ${f.heard})`).join(", ")}`] : [];
  // Post-processing: the outcome and its time, and the transcript it changed (shown here, never
  // searched or copied).
  return [line, ...route, ...server, ...fixes, ...(run.cleanup ? cleanupLines(run.cleanup) : [])].join("\n");
}
/** "Cohere Transcribe · Dutch · detected by Whisper Turbo (96% of Cohere Transcribe's languages, live;
 *  raw: Dutch 95%, in-list 99%)"; older runs may name another model, detector or "set in Settings". */
export function routeLine(run: Run) {
  const route = run.route!;
  const name = modelName(route.model);
  // Runs from the former Automatic speech model.
  if (route.mode === "automatic") return `Automatic (old): ${name}, ${languageName(route.language !== "auto" ? route.language : run.language ?? route.detected ?? "auto")}`;
  if (route.source === "fixed") return `${name} · ${languageName(route.language)} · set in Settings`;
  const percent = (p?: number) => typeof p === "number" ? `${Math.round(p * 100)}%` : "?";
  const tries = (route.attempts?.length ?? 0) > 1 ? `, ${route.attempts!.length} tries` : "";
  const raw = route.raw ? `; raw: ${languageName(route.raw)} ${percent(route.rawProbability)}, in-list ${percent(route.mass)}` : "";
  // In doubt: the previous dictation's language, else English; the unsure guess never decides.
  const unsure = route.detected ? `${detectorName(route.detector)} unsure: ${languageName(route.detected)} ${percent(route.probability)}${tries}${raw}` : `${detectorName(route.detector)} heard no language`;
  if (route.source === "previous") return `${name} · ${languageName(route.language)} · previous dictation's language (${unsure})`;
  if (route.source === "default") return `${name} · ${languageName(route.language)} · English (no earlier dictation; ${unsure})`;
  if (!route.detected) return `${name} · no speech to detect`;
  const when = { live: "live", pause: "at a pause", stop: "at the stop" }[route.source];
  return `${name} · ${languageName(route.language)} · detected by ${detectorName(route.detector)} (${percent(route.probability)} of ${name}'s languages, ${when}${tries}${raw})`;
}

/** Transcripts grouped by day. Clicking a row copies it, like a clipboard history.
 *  Memoized: the main window re-renders it only when its props change. */
export const TranscriptList = memo(function TranscriptList({ runs, copy, query = "", empty }: { runs: Run[]; copy: (text: string) => void; query?: string; empty?: ReactNode }) {
  const [copied, mark] = useCopied();
  const needle = query.trim().toLowerCase();
  const shown = needle ? runs.filter(run => `${run.text} ${run.appName ?? ""} ${run.place ?? ""}`.toLowerCase().includes(needle)) : runs;
  if (!runs.length) return <>{empty ?? <p className="empty">Your dictated words will appear here.</p>}</>;
  if (!shown.length) return <p className="empty">No transcriptions match “{query.trim()}”.</p>;
  const now = Date.now();
  return <div className="days">{byDay(shown).map(([day, items]) => <section key={day} aria-label={day}>
    <h4 className="day">{day}</h4>
    <ul className="list">{items.map(run => {
      const isCopied = copied === run.id;
      const language = languageLabel(run.language);
      return <li key={run.id}>
        <button className={`entry plain ${isCopied ? "copied" : ""} ${now - new Date(run.created).getTime() < 5000 ? "fresh" : ""}`} aria-label={`Copy transcription: ${run.text.slice(0, 80)}`} onClick={() => { copy(run.text); mark(run.id); }}>
          <span className="entry-text">{highlight(run.text, needle ? query.trim() : "")}</span>
          <span className="entry-meta">
            {(run.appId || run.appName) && <AppIcon appId={run.appId} name={run.appName ?? run.appId ?? ""}/>}
            <span className="entry-source">{run.appName && <span>{highlight(run.appName, needle ? query.trim() : "")}</span>}{run.place && <span className="entry-place">{run.place}</span>}<time dateTime={run.created} title={details(run)}>{clock(run.created)}</time></span>
            {language && <span className="tag">{language}</span>}
            {run.delivery === "not_pasted" && <span className="tag" title="Not pasted: the app changed, nothing had focus, or the paste did not land. The text was left on the clipboard.">Not pasted</span>}
            <span className="entry-action" aria-hidden="true"><CopyGlyph copied={isCopied} size={12}/><span className="swap"><span>Copy</span><span>Copied</span></span></span>
          </span>
        </button>
      </li>;
    })}</ul>
  </section>)}</div>;
});
