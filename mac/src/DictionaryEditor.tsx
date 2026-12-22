import { useEffect, useLayoutEffect, useRef, useState, type ReactNode, type RefObject } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { ChevronsUpDown, Globe, Plus, Search, X } from "lucide-react";
import type { Run } from "./transcripts";
import { AppIcon } from "./routines/AppIcon";
import { addTerms, appScopes, appsOf, dictionaryTerms, removeTerm, renameTerm, setWordApps, STORED_LIMIT, termsIn, type DictionaryApps } from "./dictionary";

export type App = { id: string; name: string };
/** "all" shows every word, "every" the words used in every app, otherwise one app. */
type Filter = "all" | "every" | App;

/** Apps to offer: recently dictated in first, then installed apps. */
export function useAppChoices(runs: Run[]) {
  const [installed, setInstalled] = useState<App[]>([]);
  useEffect(() => {
    if (isTauri()) void invoke<App[]>("installed_apps").then(setInstalled).catch(() => {});
  }, []);
  const recent = new Map<string, App>();
  for (const run of runs) if (run.appId && !recent.has(run.appId)) recent.set(run.appId, { id: run.appId, name: run.appName ?? run.appId });
  return [...recent.values(), ...installed.filter(app => !recent.has(app.id)).sort((a, b) => a.name.localeCompare(b.name))];
}

/**
 * Floats below its anchor, outside the group that would clip it, or above it
 * when there is more room there (near the window's bottom edge); its height
 * fits the room it has and scrolls beyond that. Closes on a click outside,
 * Escape, or scrolling.
 */
export function Floating({ anchor, onClose, className, label, children }: { anchor: RefObject<HTMLElement | null>; onClose: () => void; className: string; label: string; children: ReactNode }) {
  const box = useRef<HTMLDivElement>(null);
  const [place, setPlace] = useState<{ left: number; top?: number; bottom?: number; maxHeight: number }>();
  useLayoutEffect(() => {
    const rect = anchor.current?.getBoundingClientRect();
    const width = box.current?.offsetWidth ?? 0;
    const height = Math.min(box.current?.scrollHeight ?? 0, 460);
    if (!rect) return;
    const left = Math.max(8, Math.min(rect.left, window.innerWidth - width - 8));
    const below = window.innerHeight - rect.bottom - 14, above = rect.top - 14;
    // Above only when it does not fit below and there is more room above; anchored at its bottom
    // edge there, so a longer list (a search) grows upward.
    setPlace(height > below && above > below
      ? { left, bottom: window.innerHeight - rect.top + 6, maxHeight: above }
      : { left, top: rect.bottom + 6, maxHeight: below });
  }, [anchor]);
  useEffect(() => {
    const outside = (event: MouseEvent) => { if (!box.current?.contains(event.target as Node) && !anchor.current?.contains(event.target as Node)) onClose(); };
    const key = (event: KeyboardEvent) => { if (event.key === "Escape") { event.preventDefault(); event.stopPropagation(); onClose(); anchor.current?.focus(); } };
    const scroll = (event: Event) => { if (!box.current?.contains(event.target as Node)) onClose(); };
    window.addEventListener("mousedown", outside);
    window.addEventListener("keydown", key, true);
    window.addEventListener("scroll", scroll, true);
    return () => { window.removeEventListener("mousedown", outside); window.removeEventListener("keydown", key, true); window.removeEventListener("scroll", scroll, true); };
  }, [anchor, onClose]);
  return <div ref={box} className={className} role="dialog" aria-label={label}
    style={{ position: "fixed", left: place?.left ?? -9999, top: place ? place.top : 0, bottom: place?.bottom, maxHeight: place?.maxHeight,
             transformOrigin: place?.bottom !== undefined ? "bottom left" : undefined }}>{children}</div>;
}

/** Up to three app icons; with more apps the third shows how many are left. */
export function AppStack({ ids, names }: { ids: string[]; names: Record<string, string> }) {
  if (!ids.length) return null;
  const shown = ids.length > 3 ? ids.slice(0, 2) : ids;
  return <span className="app-stack">
    {shown.map(id => <AppIcon key={id} appId={id} name={names[id] ?? id}/>)}
    {ids.length > 3 && <span className="app-stack-more">+{ids.length - 2}</span>}
  </span>;
}

/** The chosen apps (each can be removed), then a search that adds one. */
function AppPicker({ ids, names, choices, onChange, query, onQuery }: { ids: string[]; names: Record<string, string>; choices: App[]; onChange: (apps: App[]) => void; query: string; onQuery: (query: string) => void }) {
  const current = ids.map(id => ({ id, name: names[id] ?? id }));
  const needle = query.trim().toLocaleLowerCase();
  const offered = choices.filter(app => !ids.includes(app.id) && (!needle || app.name.toLocaleLowerCase().includes(needle))).slice(0, needle ? 8 : 4);
  function choose(app: App) { onChange([...current, app]); onQuery(""); }
  return <>
    {current.map(app => <div className="word-app" key={app.id}><AppIcon appId={app.id} name={app.name}/><span>{app.name}</span>
      <button type="button" className="plain word-app-action" aria-label={`Remove ${app.name}`} onClick={() => onChange(current.filter(a => a.id !== app.id))}><X size={13}/></button></div>)}
    <div className="word-apps-section">Add app</div>
    <label className="word-apps-search"><Search size={12} aria-hidden="true"/><input aria-label="Search apps" placeholder="Search apps" value={query} autoFocus onChange={e => onQuery(e.target.value)} onKeyDown={e => { if (e.key === "Enter" && offered[0]) choose(offered[0]); }}/></label>
    {offered.map(app => <button type="button" className="plain word-app" key={app.id} aria-label={`Add ${app.name}`} onClick={() => choose(app)}><AppIcon appId={app.id} name={app.name}/><span>{app.name}</span><Plus size={13} className="word-app-action"/></button>)}
  </>;
}

/** A button with the chosen apps' icons that opens the app picker (Settings → Paragraphs and lists). */
export function AppsChooser({ apps, runs, label, disabled, onChange }: { apps: App[]; runs: Run[]; label: string; disabled?: boolean; onChange: (apps: App[]) => void }) {
  const choices = useAppChoices(runs);
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const button = useRef<HTMLButtonElement>(null);
  const names = Object.fromEntries(apps.map(app => [app.id, app.name]));
  return <>
    <button ref={button} type="button" aria-label={label} aria-expanded={open} disabled={disabled} onClick={() => setOpen(!open)}>
      <AppStack ids={apps.map(app => app.id)} names={names}/>{apps.length ? `${apps.length} app${apps.length === 1 ? "" : "s"}` : "Choose apps"}
    </button>
    {open && <Floating anchor={button} onClose={() => { setOpen(false); setQuery(""); }} className="word-apps" label={label}>
      <AppPicker ids={apps.map(app => app.id)} names={names} choices={choices} onChange={onChange} query={query} onQuery={setQuery}/>
      <footer><span/><button type="button" onClick={() => { setOpen(false); setQuery(""); }}>Done</button></footer>
    </Floating>}
  </>;
}

/** A word: rename it, remove an app, add one, use it in every app, or delete the word. */
function WordApps({ term, ids, names, choices, onChange, onRename, onDelete, onDone }: { term: string; ids: string[]; names: Record<string, string>; choices: App[]; onChange: (apps: App[]) => void; onRename: (name: string) => string | undefined; onDelete: () => void; onDone: () => void }) {
  const [query, setQuery] = useState("");
  const [name, setName] = useState(term);
  const [error, setError] = useState("");
  // The new name is saved on Enter, when the field loses focus, and when the popover closes.
  const commit = useRef(() => {});
  commit.current = () => { if (name.trim() && name.trim() !== term) setError(onRename(name) ?? ""); };
  useEffect(() => () => commit.current(), []);
  return <>
    <header><input className="word-name" aria-label="Word" value={name} spellCheck={false}
      onChange={e => { setName(e.target.value); setError(""); }} onBlur={() => commit.current()}
      onKeyDown={e => { if (e.key === "Enter") { e.preventDefault(); commit.current(); } }}/>
      <p className={error ? "word-name-error" : undefined}>{error || (ids.length ? "Used only when you dictate in these apps." : "Used in every app.")}</p></header>
    <AppPicker ids={ids} names={names} choices={choices} onChange={onChange} query={query} onQuery={setQuery}/>
    {ids.length > 0 && !query.trim() && <button type="button" className="plain word-app" onClick={() => onChange([])}><span className="app-icon"><Globe size={14}/></span><span>Use in every app</span><Plus size={13} className="word-app-action"/></button>}
    <footer><button type="button" className="plain word-delete" onClick={onDelete}>Delete word</button><button type="button" onClick={onDone}>Done</button></footer>
  </>;
}

/** Dictionary words as chips with their apps, filtered by app. Click a word to change its apps. */
export function DictionaryEditor({ text, apps, runs, disabled, onChange }: { text: string; apps: DictionaryApps; runs: Run[]; disabled: boolean; onChange: (text: string, apps: DictionaryApps) => void }) {
  const [draft, setDraft] = useState("");
  const [note, setNote] = useState("");
  const [filter, setFilter] = useState<Filter>("all");
  const [menu, setMenu] = useState(false);
  const [editing, setEditing] = useState<string>();
  // Bumped when a word is opened, so renaming the open word keeps its popover in place.
  const [opened, setOpened] = useState(0);
  const filterButton = useRef<HTMLButtonElement>(null);
  const wordButton = useRef<HTMLButtonElement | null>(null);
  const choices = useAppChoices(runs);
  const all = dictionaryTerms(text);
  const global = termsIn(text, apps, null);
  const scopes = appScopes(text, apps).sort((a, b) => b.count - a.count || a.name.localeCompare(b.name));
  const app = typeof filter === "object" ? filter : null;
  const terms = filter === "all" ? all : termsIn(text, apps, app?.id ?? null);
  const names = { ...Object.fromEntries(choices.map(a => [a.id, a.name])), ...apps.names };
  function pick(next: Filter) { setFilter(next); setMenu(false); setNote(""); setDraft(""); }
  function add(value: string) {
    const result = addTerms(text, apps, app, value.split(/[,\n]/));
    if ("error" in result) { setNote(result.error); return; }
    setNote(result.note ?? ""); setDraft(""); onChange(result.text, result.apps);
  }
  function removeLast() {
    const result = removeTerm(text, apps, app?.id ?? null, terms[terms.length - 1]);
    onChange(result.text, result.apps);
  }
  const count = (f: Filter) => f === "all" ? all.length : f === "every" ? global.length : scopes.find(s => s.id === f.id)?.count ?? 0;
  const hint = app ? `New words here are used only in ${app.name}` : filter === "every" ? "New words here are used in every app" : "Click a word to rename it or choose its apps";
  const meta = app
    ? `${terms.length} only in ${app.name} · ${app.name} dictations also use the ${global.length} words for every app`
    : filter === "every" ? `${global.length} used in every app`
    : `${all.length} words · ${global.length} used in every app`;
  const menuApps = app && !scopes.some(s => s.id === app.id) ? [...scopes, { ...app, count: 0 }] : scopes;
  return <div className="block">
    <div className="dictionary-bar">
      <button ref={filterButton} type="button" className="dictionary-filter" aria-haspopup="menu" aria-expanded={menu} disabled={disabled} onClick={() => setMenu(open => !open)}>
        {app && <AppIcon appId={app.id} name={app.name}/>}{filter === "every" && <Globe size={14} aria-hidden="true"/>}
        <span>{app ? app.name : filter === "every" ? "Every app" : "All words"}</span><span className="dictionary-filter-count">{count(filter)}</span><ChevronsUpDown size={12} className="chevrons" aria-hidden="true"/>
      </button>
      <span className="meta">{hint}</span>
    </div>
    {menu && <Floating anchor={filterButton} onClose={() => setMenu(false)} className="menu dictionary-menu" label="Show words for">
      <button type="button" className="plain" role="menuitem" onClick={() => pick("all")}><span>All words</span><span className="menu-count">{all.length}</span></button>
      <button type="button" className="plain" role="menuitem" onClick={() => pick("every")}><span className="app-icon"><Globe size={14}/></span><span>Every app</span><span className="menu-count">{global.length}</span></button>
      {menuApps.length > 0 && <><hr/><div className="menu-label">Apps</div></>}
      {menuApps.map(scope => <button type="button" className="plain" role="menuitem" key={scope.id} onClick={() => pick({ id: scope.id, name: scope.name })}>
        <AppIcon appId={scope.id} name={scope.name}/><span>{scope.name}</span><span className="menu-count">{scope.count}</span></button>)}
    </Floating>}
    <div className="tokens" role="list" aria-label="Dictionary words">
      {terms.map((term, index) => { const ids = appsOf(apps, term); return <span role="listitem" key={index}>
        <button type="button" className={`plain token word${ids.length ? "" : " word-everywhere"}`} aria-expanded={editing === term} disabled={disabled}
          aria-label={`${term}, ${ids.length ? `used in ${ids.map(id => names[id] ?? id).join(", ")}` : "used in every app"}`}
          onClick={e => { wordButton.current = e.currentTarget; setOpened(n => n + 1); setEditing(current => current === term ? undefined : term); }}>
          <span>{term}</span><AppStack ids={ids} names={names}/>
        </button>
      </span>; })}
      <form className="token-add" onSubmit={e => { e.preventDefault(); if (draft.trim()) add(draft); }}>
        <input aria-label={app ? `Add a dictionary word for ${app.name}` : "Add a dictionary word"} value={draft} disabled={disabled} placeholder={app ? `Add a word for ${app.name}…` : terms.length ? "Add…" : "Add a name or phrase"} onChange={e => { const value = e.target.value; if (/[,\n]/.test(value)) add(value); else setDraft(value); }} onKeyDown={e => { if (e.key === "Backspace" && !draft && terms.length) removeLast(); }}/>
      </form>
    </div>
    {editing && all.includes(editing) && <Floating key={opened} anchor={wordButton} onClose={() => setEditing(undefined)} className="word-apps" label={`Apps for ${editing}`}>
      <WordApps term={editing} ids={appsOf(apps, editing)} names={names} choices={choices}
        onChange={chosen => { const result = setWordApps(text, apps, editing, chosen); onChange(result.text, result.apps); }}
        onRename={value => {
          const result = renameTerm(text, apps, editing, value);
          if ("error" in result) return result.error;
          // Keep the popover on the renamed word, unless it is closing.
          setEditing(current => current === undefined ? undefined : result.name);
          onChange(result.text, result.apps);
        }}
        onDelete={() => { const result = removeTerm(text, apps, null, editing); setEditing(undefined); onChange(result.text, result.apps); }}
        onDone={() => setEditing(undefined)}/>
    </Floating>}
    <p className="meta">{note || meta}</p>
    {all.length >= STORED_LIMIT && !note && <p className="meta">The dictionary is full ({STORED_LIMIT} words).</p>}
  </div>;
}
