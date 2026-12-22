/**
 * One dictionary. A word with no apps is used everywhere; a word with apps is
 * used only when dictating in one of them. Words stay in `operator.dictionary`
 * (so older builds read them all as global); app tags live in
 * `operator.dictionaryApps`.
 */

/** Words stored in total. */
export const STORED_LIMIT = 300;
/** Words sent with one recording: all of them. Cohere takes no prompt, so the
 * words feed only the term fix and Qwen's Dictionary decisions. */
export const RECORDING_LIMIT = STORED_LIMIT;

export type DictionaryApps = {
  /** App ID → display name, for apps that have words. */
  names: Record<string, string>;
  /** Lowercase word → app IDs. Missing or empty means all apps. */
  words: Record<string, string[]>;
};

export const noApps: DictionaryApps = { names: {}, words: {} };

const clean = (term: string) => term.trim().replace(/\s+/g, " ").slice(0, 80);
const key = (term: string) => term.toLocaleLowerCase();

/** Words from the saved text: comma or newline separated, trimmed, without duplicates. */
export function dictionaryTerms(text: string) {
  const seen = new Set<string>();
  return text.split(/[,\n]/).map(clean).filter(term => term && !seen.has(key(term)) && seen.add(key(term)));
}

/** Accept only well-formed stored data. */
export function readApps(value: unknown): DictionaryApps {
  if (!value || typeof value !== "object") return noApps;
  const { names, words } = value as Partial<DictionaryApps>;
  const result: DictionaryApps = { names: {}, words: {} };
  if (names && typeof names === "object")
    for (const [id, name] of Object.entries(names)) if (typeof name === "string") result.names[id] = name;
  if (words && typeof words === "object")
    for (const [term, ids] of Object.entries(words))
      if (Array.isArray(ids)) {
        const kept = ids.filter((id): id is string => typeof id === "string" && !!id);
        if (kept.length) result.words[key(term)] = [...new Set(kept)];
      }
  return result;
}

export const appsOf = (apps: DictionaryApps, term: string) => apps.words[key(term)] ?? [];

/** Words for one scope: `null` is all apps, otherwise one app ID. */
export function termsIn(text: string, apps: DictionaryApps, scope: string | null) {
  return dictionaryTerms(text).filter(term => {
    const ids = appsOf(apps, term);
    return scope === null ? ids.length === 0 : ids.includes(scope);
  });
}

/** Apps that have words, with their word counts, by name. */
export function appScopes(text: string, apps: DictionaryApps) {
  const counts = new Map<string, number>();
  for (const term of dictionaryTerms(text)) for (const id of appsOf(apps, term)) counts.set(id, (counts.get(id) ?? 0) + 1);
  return [...counts].map(([id, count]) => ({ id, name: apps.names[id] ?? id, count })).sort((a, b) => a.name.localeCompare(b.name));
}

/**
 * Words for a recording in `appId`: that app's words first, then words for
 * all apps. Whisper's prompt is small; if it fills up, global words are cut first.
 */
export function wordsFor(text: string, apps: DictionaryApps, appId?: string) {
  const own = appId ? termsIn(text, apps, appId) : [];
  return [...own, ...termsIn(text, apps, null)].slice(0, RECORDING_LIMIT);
}

/** Drop tags for removed words and names for apps without words. */
function tidy(text: string, apps: DictionaryApps): DictionaryApps {
  const words: Record<string, string[]> = {};
  const used = new Set<string>();
  for (const term of dictionaryTerms(text)) {
    const ids = appsOf(apps, term);
    if (ids.length) { words[key(term)] = ids; ids.forEach(id => used.add(id)); }
  }
  const names = Object.fromEntries(Object.entries(apps.names).filter(([id]) => used.has(id)));
  return { names, words };
}

export type Change = { text: string; apps: DictionaryApps; note?: string } | { error: string };

/**
 * Add words to a scope. A word already used in all apps stays that way. Adding
 * a word to all apps removes its app tags.
 */
export function addTerms(text: string, apps: DictionaryApps, scope: { id: string; name: string } | null, values: string[]): Change {
  const terms = dictionaryTerms(text);
  const added = values.map(clean).filter(Boolean);
  const next = dictionaryTerms([...terms, ...added].join("\n"));
  if (next.length > STORED_LIMIT) return { error: `The dictionary holds up to ${STORED_LIMIT} words.` };
  const words = { ...apps.words };
  const names = { ...apps.names };
  const global: string[] = [];
  for (const term of added) {
    const k = key(term);
    const existing = terms.some(t => key(t) === k);
    if (scope === null) delete words[k];
    else if (!existing || words[k]?.length) {
      words[k] = [...new Set([...(words[k] ?? []), scope.id])];
      names[scope.id] = scope.name;
    } else global.push(terms.find(t => key(t) === k)!);
  }
  const nextText = next.join("\n");
  const note = global.length ? `${global.map(t => `“${t}”`).join(", ")} ${global.length === 1 ? "is" : "are"} already used in all apps.` : undefined;
  return { text: nextText, apps: tidy(nextText, { names, words }), note };
}

/** Remove a word from a scope. A word left without apps is deleted, never made global. */
export function removeTerm(text: string, apps: DictionaryApps, scope: string | null, term: string): { text: string; apps: DictionaryApps } {
  const k = key(term);
  const rest = appsOf(apps, term).filter(id => id !== scope);
  const words = { ...apps.words };
  let terms = dictionaryTerms(text);
  if (scope === null || rest.length === 0) { terms = terms.filter(t => key(t) !== k); delete words[k]; }
  else words[k] = rest;
  const nextText = terms.join("\n");
  return { text: nextText, apps: tidy(nextText, { names: apps.names, words }) };
}

/** Rename a word in place: it keeps its position and apps. A name another word already has is refused. */
export function renameTerm(text: string, apps: DictionaryApps, from: string, to: string): { text: string; apps: DictionaryApps; name: string } | { error: string } {
  if (/[,\n]/.test(to)) return { error: "A word can't contain a comma." };
  const name = clean(to);
  if (!name) return { error: "Type a word, or use Delete word." };
  const k = key(from);
  const terms = dictionaryTerms(text);
  if (key(name) !== k && terms.some(t => key(t) === key(name))) return { error: `“${name}” is already in the dictionary.` };
  const words = { ...apps.words };
  const ids = words[k];
  delete words[k];
  if (ids?.length) words[key(name)] = ids;
  const nextText = terms.map(t => key(t) === k ? name : t).join("\n");
  return { text: nextText, apps: tidy(nextText, { names: apps.names, words }), name };
}

/** Replace a word's apps. An empty list makes the word used in every app. */
export function setWordApps(text: string, apps: DictionaryApps, term: string, chosen: { id: string; name: string }[]): { text: string; apps: DictionaryApps } {
  const words = { ...apps.words };
  const names = { ...apps.names };
  const ids = [...new Set(chosen.map(app => app.id))];
  if (ids.length) words[key(term)] = ids; else delete words[key(term)];
  for (const app of chosen) names[app.id] = app.name;
  return { text, apps: tidy(text, { names, words }) };
}

/** Dictionary → Export/Import: one JSON file that moves the words between installations. */
export const FILE_FORMAT = "operator-dictionary";
export const FILE_VERSION = 1;
type FileWord = { word: string; apps?: { id: string; name: string }[] };

/** The export file: every word in order, each with its apps (none means every app). */
export function dictionaryFile(text: string, apps: DictionaryApps, app: string, exported = new Date()) {
  const words: FileWord[] = dictionaryTerms(text).map(word => {
    const ids = appsOf(apps, word);
    return ids.length ? { word, apps: ids.map(id => ({ id, name: apps.names[id] ?? id })) } : { word };
  });
  return JSON.stringify({ format: FILE_FORMAT, version: FILE_VERSION, app, exported: exported.toISOString(), words }, null, 2) + "\n";
}

export type Merge = { text: string; apps: DictionaryApps; added: number; present: number; full: number } | { error: string };

/**
 * Import: adds missing words at the end (with their apps) and adds missing apps to words that
 * already have apps. Never deletes, reorders or narrows: a word used in every app stays so,
 * and a word with apps keeps them when the file has it for every app.
 */
export function mergeDictionary(text: string, apps: DictionaryApps, file: string): Merge {
  const notDictionary = { error: "This file is not an Operator dictionary. Choose a file made with Export." };
  let data: unknown;
  try { data = JSON.parse(file); } catch { return notDictionary; }
  if (!data || typeof data !== "object") return notDictionary;
  const { format, version, words } = data as { format?: unknown; version?: unknown; words?: unknown };
  if (format !== FILE_FORMAT || typeof version !== "number" || !Array.isArray(words)) return notDictionary;
  if (version > FILE_VERSION) return { error: "This dictionary comes from a newer Operator. Update Operator to import it." };
  const terms = dictionaryTerms(text);
  const known = new Map(terms.map(term => [key(term), term]));
  const next = { names: { ...apps.names }, words: { ...apps.words } };
  let added = 0, present = 0, full = 0;
  for (const entry of words) {
    if (!entry || typeof entry !== "object") continue;
    const raw = (entry as FileWord).word;
    const word = typeof raw === "string" ? clean(raw.replace(/[,\n]/g, " ")) : "";
    if (!word) continue;
    const list = Array.isArray((entry as FileWord).apps) ? (entry as FileWord).apps! : [];
    const tags = list.filter(a => a && typeof a.id === "string" && a.id && typeof a.name === "string");
    const k = key(word);
    if (known.has(k)) {
      present += 1;
      const own = next.words[k] ?? [];
      if (own.length && tags.length) next.words[k] = [...new Set([...own, ...tags.map(a => a.id)])];
      else continue;
    } else {
      if (terms.length >= STORED_LIMIT) { full += 1; continue; }
      terms.push(word); known.set(k, word); added += 1;
      if (tags.length) next.words[k] = [...new Set(tags.map(a => a.id))];
    }
    for (const a of tags) if (next.words[k]?.includes(a.id)) next.names[a.id] ??= a.name;
  }
  const nextText = terms.join("\n");
  return { text: nextText, apps: tidy(nextText, next), added, present, full };
}

/** "Added 42 words, 3 already there." */
export function mergeSummary(result: { added: number; present: number; full: number }) {
  const words = (n: number) => `${n} word${n === 1 ? "" : "s"}`;
  const parts = [`Added ${words(result.added)}`];
  if (result.present) parts.push(`${result.present} already there`);
  if (result.full) parts.push(`${words(result.full)} not added: the dictionary holds up to ${STORED_LIMIT}`);
  return `${parts.join(", ")}.`;
}
