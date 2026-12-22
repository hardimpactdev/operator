import { useEffect, useState } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { X } from "lucide-react";
import { Row } from "./ui";
import { productName } from "./product";

/** One origin's recent requests (src-tauri/src/origins.rs, `Activity`). */
export type WebsiteActivity = { origin: string; last: number; count: number; outcome: "allowed" | "token" | "waiting" | "denied" | "blocked"; action: string };
export type WebsiteOverview = { allowed: { entry: string; detail: string }[]; ask: boolean; activity: WebsiteActivity[]; timeoutSeconds: number };

const outcomes: Record<WebsiteActivity["outcome"], string> = {
  allowed: "Allowed", token: "Allowed with the token", waiting: "Waiting for your answer", denied: "Denied", blocked: "Blocked",
};
/** "just now", "5 min ago", or the time of day. */
export function ago(ms: number, now = Date.now()) {
  const seconds = Math.max(0, (now - ms) / 1000);
  if (seconds < 60) return "just now";
  if (seconds < 3600) return `${Math.floor(seconds / 60)} min ago`;
  return new Date(ms).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
}
/** For a pattern like *.abc.test: the domain itself, which the pattern does not cover. */
export function patternBase(entry: string) {
  const host = entry.replace(/^https?:\/\//, "").replace(/:\d+$/, "");
  return host.startsWith("*.") && host.slice(2).includes(".") ? host.slice(2) : undefined;
}

/** Settings → Local API: the ask switch, the allowed websites, adding one, and recent activity.
 *  Rust validates entries and keeps the list in control.json; this view polls it every 2 s so
 *  approvals from the prompt and new activity show up. */
export function ApiWebsites() {
  const [overview, setOverview] = useState<WebsiteOverview>({ allowed: [], ask: true, activity: [], timeoutSeconds: 60 });
  const [draft, setDraft] = useState("");
  const [error, setError] = useState("");
  const [hint, setHint] = useState<string>();
  async function refresh() {
    try { setOverview(await invoke<WebsiteOverview>("control_origins")); }
    catch (e) { setError(String(e)); }
  }
  useEffect(() => {
    if (!isTauri()) return;
    void refresh();
    const timer = setInterval(() => void refresh(), 2000);
    return () => clearInterval(timer);
  }, []);
  async function add(text: string) {
    setError(""); setHint(undefined);
    try {
      const entry = await invoke<string>("add_control_origin", { entry: text });
      setDraft("");
      const base = patternBase(entry);
      if (base && !overview.allowed.some(item => item.entry === base)) setHint(base);
    } catch (e) { setError(String(e)); }
    await refresh();
  }
  async function remove(entry: string) {
    setError("");
    try { await invoke("remove_control_origin", { entry }); }
    catch (e) { setError(String(e)); }
    await refresh();
  }
  async function setAsk(ask: boolean) {
    setError("");
    try { await invoke("set_control_ask", { ask }); }
    catch (e) { setError(String(e)); }
    await refresh();
  }
  const listed = new Set(overview.allowed.map(item => item.entry));
  return <>
    <Row title="Ask when a website wants access" detail={overview.ask
      ? `A website that is not listed waits up to ${overview.timeoutSeconds} seconds while ${productName} asks you.`
      : "Websites that are not listed are refused."}>
      <input aria-label="Ask when a website wants access" type="checkbox" role="switch" checked={overview.ask} onChange={e => void setAsk(e.target.checked)}/>
    </Row>
    <Row as="div" title="Allowed websites" detail={overview.allowed.length ? undefined : "None yet. Websites you allow appear here."}/>
    {overview.allowed.map(({ entry, detail }) => <Row key={entry} as="div" title={<code className="website">{entry}</code>} detail={detail}>
      <button className="icon-button" aria-label={`Remove ${entry}`} title="Remove" onClick={() => void remove(entry)}><X size={14}/></button>
    </Row>)}
    <Row as="div" title={<input className="website-input" aria-label="Website to allow" placeholder="http://myapp.test:8000 or *.test" value={draft} spellCheck={false} autoCapitalize="off" autoCorrect="off"
      onChange={e => { setDraft(e.target.value); setError(""); }} onKeyDown={e => { if (e.key === "Enter" && draft.trim()) void add(draft); }}/>}
      detail={error ? <span role="alert">{error}</span> : hint ? `That pattern does not include ${hint} itself.` : "An origin, a host (any port), or a pattern such as *.test or *.abc.test."}>
      {hint && !draft.trim() && <button className="quiet" aria-label={`Add ${hint}`} onClick={() => void add(hint)}>Add {hint}</button>}
      <button aria-label="Add website" disabled={!draft.trim()} onClick={() => void add(draft)}>Add</button>
    </Row>
    {overview.activity.length > 0 && <Row as="div" title="Recent websites" detail={`Requests since ${productName} started`}/>}
    {overview.activity.map(item => <Row key={item.origin} as="div" title={<code className="website">{item.origin}</code>}
      detail={`${outcomes[item.outcome]} · ${item.count} request${item.count === 1 ? "" : "s"} · ${ago(item.last)} · ${item.action}`}>
      {(item.outcome === "denied" || item.outcome === "blocked") && !listed.has(item.origin) && <button aria-label={`Allow ${item.origin}`} onClick={() => void add(item.origin)}>Allow</button>}
    </Row>)}
  </>;
}
