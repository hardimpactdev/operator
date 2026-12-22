/**
 * Generic dictionary words sync with the Operator server. A word with no apps is
 * generic and is the same list on every signed-in app. A word tagged to apps
 * stays on this Mac.
 */
import { addTerms, appsOf, dictionaryTerms, removeTerm, termsIn, type DictionaryApps } from "./dictionary";

export type SyncState = {
  /** Server time of the last pull. Null until the first full list. */
  since: number | null;
  /** Lowercase spelling → server id, for generic words only. */
  ids: Record<string, string>;
  pendingPuts: string[];
  pendingDeletes: string[];
};

export type RemoteWord = {
  id: string;
  word: string;
  apps?: { id: string; name: string }[];
  deleted_at?: number | null;
};

export const emptySync: SyncState = { since: null, ids: {}, pendingPuts: [], pendingDeletes: [] };

const key = (term: string) => term.toLocaleLowerCase();

export function readSync(value: unknown): SyncState {
  if (!value || typeof value !== "object") return emptySync;
  const raw = value as Partial<SyncState>;
  const ids: Record<string, string> = {};
  if (raw.ids && typeof raw.ids === "object")
    for (const [term, id] of Object.entries(raw.ids)) if (typeof id === "string" && id) ids[key(term)] = id;
  const list = (items: unknown) => Array.isArray(items) ? items.filter((id): id is string => typeof id === "string" && !!id) : [];
  return { since: typeof raw.since === "number" ? raw.since : null, ids, pendingPuts: list(raw.pendingPuts), pendingDeletes: list(raw.pendingDeletes) };
}

/** New ids for generic words, and deletes for generic words that left or gained apps. */
export function track(text: string, apps: DictionaryApps, state: SyncState, uuid: () => string = () => crypto.randomUUID()): SyncState {
  const generic = new Set(termsIn(text, apps, null).map(key));
  const ids = { ...state.ids };
  const pendingPuts = new Set(state.pendingPuts);
  const pendingDeletes = new Set(state.pendingDeletes);
  for (const [term, id] of Object.entries(ids)) {
    if (generic.has(term)) continue;
    delete ids[term];
    pendingPuts.delete(id);
    pendingDeletes.add(id);
  }
  for (const term of termsIn(text, apps, null)) {
    const spelling = key(term);
    if (ids[spelling]) continue;
    const id = uuid();
    ids[spelling] = id;
    pendingPuts.add(id);
    pendingDeletes.delete(id);
  }
  return { since: state.since, ids, pendingPuts: [...pendingPuts], pendingDeletes: [...pendingDeletes] };
}

export function pendingPutWords(text: string, state: SyncState) {
  return dictionaryTerms(text).flatMap(word => {
    const id = state.ids[key(word)];
    return id && state.pendingPuts.includes(id) ? [{ id, word }] : [];
  });
}

export function notePut(state: SyncState, id: string): SyncState {
  return { ...state, pendingPuts: state.pendingPuts.filter(item => item !== id) };
}

export function noteDeleted(state: SyncState, id: string): SyncState {
  return { ...state, pendingDeletes: state.pendingDeletes.filter(item => item !== id) };
}

function idFor(state: SyncState, id: string) {
  return Object.entries(state.ids).find(([, value]) => value === id)?.[0];
}

/**
 * Fold a server page into the local dictionary. Words with apps are skipped.
 * A generic word removed on the server is removed here. App-tagged words on
 * this Mac are left as they are.
 */
export function applyRemote(text: string, apps: DictionaryApps, state: SyncState, words: RemoteWord[], now: number): { text: string; apps: DictionaryApps; state: SyncState } {
  const full = state.since == null;
  let nextText = text;
  let nextApps = apps;
  const ids = { ...state.ids };
  const pendingPuts = new Set(state.pendingPuts);
  const pendingDeletes = new Set(state.pendingDeletes);
  const seen = new Set<string>();

  const dropGeneric = (id: string) => {
    const spelling = idFor({ ...state, ids }, id);
    if (!spelling) return;
    const term = dictionaryTerms(nextText).find(item => key(item) === spelling);
    if (term && appsOf(nextApps, term).length === 0) {
      const removed = removeTerm(nextText, nextApps, null, term);
      nextText = removed.text;
      nextApps = removed.apps;
    }
    delete ids[spelling];
    pendingPuts.delete(id);
  };

  for (const word of words) {
    if (!word || typeof word.id !== "string" || typeof word.word !== "string") continue;
    if (word.apps?.length) {
      dropGeneric(word.id);
      continue;
    }
    if (word.deleted_at != null) {
      dropGeneric(word.id);
      pendingDeletes.delete(word.id);
      continue;
    }
    seen.add(word.id);
    const spelling = key(word.word);
    const previous = idFor({ ...state, ids }, word.id);
    if (previous && previous !== spelling) dropGeneric(word.id);
    const local = dictionaryTerms(nextText).find(item => key(item) === spelling);
    if (local && appsOf(nextApps, local).length > 0) continue;
    if (!local) {
      const added = addTerms(nextText, nextApps, null, [word.word]);
      if ("error" in added) continue;
      nextText = added.text;
      nextApps = added.apps;
    }
    const old = ids[spelling];
    if (old && old !== word.id) pendingPuts.delete(old);
    ids[spelling] = word.id;
    pendingPuts.delete(word.id);
    pendingDeletes.delete(word.id);
  }

  if (full) {
    for (const term of termsIn(nextText, nextApps, null)) {
      const id = ids[key(term)];
      if (!id || pendingPuts.has(id) || seen.has(id)) continue;
      const removed = removeTerm(nextText, nextApps, null, term);
      nextText = removed.text;
      nextApps = removed.apps;
      delete ids[key(term)];
    }
  }

  return { text: nextText, apps: nextApps, state: { since: now, ids, pendingPuts: [...pendingPuts], pendingDeletes: [...pendingDeletes] } };
}
