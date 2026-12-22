import { useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { RefreshCw, Trash2 } from "lucide-react";
import { withTrial } from "./skills";
import { routines } from "./store";
import { layouts, type Inventory } from "./plan";
import { customTriggers, storeCustomTriggers, validLink, type CustomTrigger, type TriggerAction } from "./triggers";
import { Disclosure, Row } from "../ui";
import { Calibrate } from "./Calibrate";
import { calibrationRecorder } from "./calibration";

type Phrase = { say: string; does: string };
const layoutWords: Record<string, string> = { left_half: "Left", right_half: "Right", top_half: "Top", bottom_half: "Bottom", top_left: "Top left", top_right: "Top right", bottom_left: "Bottom left", bottom_right: "Bottom right", maximize: "Full screen" };

/** Rows for Settings → Triggers: what commands can act on, your own triggers, and the phrases that reach them. */
export function InventoryPanel({ busy }: { busy: boolean }) {
  const [inventory, setInventory] = useState<Inventory>();
  const [synced, setSynced] = useState("");
  const [syncing, setSyncing] = useState(false);
  const [failed, setFailed] = useState(false);
  const [triggers, setTriggers] = useState(customTriggers());
  const [filter, setFilter] = useState("");
  const [message, setMessage] = useState("");
  const [calibrating, setCalibrating] = useState("");
  const [calibrateTarget, setCalibrateTarget] = useState("");
  const [draft, setDraft] = useState({ name: "", phrases: "", kind: "link" as "link" | "app" | "room", url: "", appId: "", room: "" });

  async function load(refresh: boolean) {
    setSyncing(true); setFailed(false);
    try {
      setInventory(withTrial(await invoke<Inventory>("routine_inventory", { refresh })));
      setSynced(new Date().toLocaleTimeString([], { hour: "numeric", minute: "2-digit" }));
    } catch { setFailed(true); }
    finally { setSyncing(false); }
  }
  useEffect(() => {
    void load(false);
    const refresh = () => { setTriggers(customTriggers()); setInventory(current => current && withTrial(current)); };
    window.addEventListener("operator-triggers", refresh); window.addEventListener("operator-routines", refresh);
    return () => { window.removeEventListener("operator-triggers", refresh); window.removeEventListener("operator-routines", refresh); };
  }, []);

  function save(items: CustomTrigger[], done: string) {
    try { storeCustomTriggers(items); setMessage(done); return true; }
    catch (error) { setMessage(error instanceof Error ? error.message : String(error)); return false; }
  }
  function add() {
    const phrases = draft.phrases.split(",").map(p => p.trim()).filter(Boolean);
    if (draft.kind === "link" && !validLink(draft.url.trim())) { setMessage("Enter a full URL, like conn://… or https://…"); return; }
    if (draft.kind === "app" && !draft.appId) { setMessage("Choose the app this name should open."); return; }
    if (draft.kind === "room" && !draft.room) { setMessage("Choose the room this name should switch to."); return; }
    const action: TriggerAction = draft.kind === "link" ? { kind: "link", url: draft.url.trim() } : draft.kind === "app" ? { kind: "app", appId: draft.appId } : { kind: "room", room: draft.room };
    if (save([...triggers, { id: crypto.randomUUID(), name: draft.name.trim(), phrases, action }], `Added “${draft.name.trim()}”. It works right away.`)) setDraft({ ...draft, name: "", phrases: "", url: "" });
  }

  const apps = [...(inventory?.apps ?? [])].sort((a, b) => a.name.localeCompare(b.name));
  const appName = (id: string) => apps.find(a => a.id === id)?.name ?? id;
  const rooms = [...(inventory?.rooms ?? [])].sort((a, b) => a.name.localeCompare(b.name));
  const targetOf = (value: string): { action: TriggerAction; name: string } => {
    const [kind, id] = [value.slice(0, value.indexOf(":")), value.slice(value.indexOf(":") + 1)];
    return kind === "room" ? { action: { kind: "room", room: id }, name: rooms.find(r => r.slug === id)?.name ?? id } : { action: { kind: "app", appId: id }, name: appName(id) };
  };
  const does = (action: TriggerAction) => action.kind === "link" ? `Opens ${action.url}` : action.kind === "app" ? `Opens ${appName(action.appId)}` : `Switches to ${rooms.find(r => r.slug === action.room)?.name ?? action.room} (room)`;
  const phrases: Phrase[] = !inventory ? [] : [
    ...triggers.map(t => ({ say: [t.name, ...t.phrases].join(" · "), does: does(t.action) })),
    ...routines().filter(r => r.enabled && !r.corrected).map(r => ({ say: r.title, does: `Runs a saved command (${r.plan.steps.length} step${r.plan.steps.length === 1 ? "" : "s"})` })),
    ...(inventory.rooms ?? []).map(r => ({ say: [r.name, ...r.aliases, ...(r.learned ?? []), `Switch to ${r.name}`].join(" · "), does: "Switches room" })),
    ...apps.map(a => ({ say: [a.name, ...a.aliases].join(" · "), does: "Opens the app; also “… left”, “… full screen”, “… to the <display>”, “Close …”, “Quit …”, “Force quit …”" })),
    ...layouts.map(l => ({ say: layoutWords[l], does: "Moves the current window" })),
    ...inventory.displays.map(d => ({ say: [d.name, ...(d.builtin ? ["Laptop", "Built-in"] : []), ...(d.primary ? ["Main"] : [])].join(" · "), does: "A display: “T3 to the …”, “Chrome left on the …”" })),
    ...(inventory.displays.length === 2 ? [{ say: "The other screen", does: "The display the window is not on" }] : []),
    { say: "Open github dot com · Go to example.com in Safari", does: "Opens a web address you say in full" },
  ];
  const shown = phrases.filter(r => !filter || `${r.say} ${r.does}`.toLowerCase().includes(filter.toLowerCase())).slice(0, 150);
  const counts = inventory ? `${inventory.apps.length} apps · ${inventory.rooms?.length ?? 0} rooms · ${inventory.displays.length} display${inventory.displays.length === 1 ? "" : "s"}${synced ? ` · updated ${synced}` : ""}` : failed ? "Unavailable right now. Try Sync now." : "Loading…";

  return <>
    <Row as="div" title="Apps, rooms and displays" detail={counts}><button disabled={busy || syncing} onClick={() => void load(true)}><RefreshCw size={13} className={syncing ? "spin" : undefined}/>{syncing ? "Syncing" : "Sync now"}</button></Row>
    {triggers.map(t => <Row as="div" key={t.id} title={t.name} detail={<>{t.phrases.length ? `Also “${t.phrases.join("”, “")}” · ` : ""}{t.action.kind === "link" ? t.action.url : does(t.action)}</>}>
      <button className="icon-button" aria-label={`Delete trigger ${t.name}`} disabled={busy} onClick={() => save(triggers.filter(x => x.id !== t.id), `Deleted “${t.name}”`)}><Trash2 size={14}/></button>
    </Row>)}
    <Disclosure title="Add a trigger" detail="A name you say that opens a link, such as conn://…, opens an app or switches room. Fix match in the command history adds them too.">
      <label className="field">Name<input aria-label="Trigger name" value={draft.name} maxLength={80} placeholder="T3 DLF" onChange={e => setDraft({ ...draft, name: e.target.value })}/></label>
      <label className="field">Other ways it may be heard (optional, comma separated)<input aria-label="Trigger phrases" value={draft.phrases} placeholder="D3 DLF" onChange={e => setDraft({ ...draft, phrases: e.target.value })}/></label>
      <label className="field">Action<select aria-label="Trigger action" value={draft.kind} onChange={e => setDraft({ ...draft, kind: e.target.value as "link" | "app" | "room" })}><option value="link">Open a link</option><option value="app">Open an app</option><option value="room">Switch room</option></select></label>
      {draft.kind === "link"
        ? <label className="field">Link<input aria-label="Trigger link" value={draft.url} placeholder="conn://…" onChange={e => setDraft({ ...draft, url: e.target.value })}/></label>
        : draft.kind === "app"
        ? <label className="field">App<select aria-label="Trigger app" value={draft.appId} onChange={e => setDraft({ ...draft, appId: e.target.value })}><option value="">Choose an app…</option>{apps.map(a => <option key={a.id} value={a.id}>{a.name}</option>)}</select></label>
        : <label className="field">Room<select aria-label="Trigger room" value={draft.room} onChange={e => setDraft({ ...draft, room: e.target.value })}><option value="">Choose a room…</option>{rooms.map(r => <option key={r.slug} value={r.slug}>{r.name}</option>)}</select></label>}
      <div className="button-row"><button className="primary" disabled={busy || !draft.name.trim()} onClick={add}>Add trigger</button></div>
    </Disclosure>
    {calibrationRecorder() && <Disclosure title="Calibrate a command" detail="Say a room or app name ten times. Commands that sound like it then reach it. Calibrate again to add more takes.">
      {!calibrating ? <>
        <label className="field">Room or app<select aria-label="Calibrate target" value={calibrateTarget} onChange={e => setCalibrateTarget(e.target.value)}>
          <option value="">Choose a room or app…</option>
          {rooms.length > 0 && <optgroup label="Rooms">{rooms.map(r => <option key={r.slug} value={`room:${r.slug}`}>{r.name}</option>)}</optgroup>}
          <optgroup label="Apps">{apps.map(a => <option key={a.id} value={`app:${a.id}`}>{a.name}</option>)}</optgroup>
        </select></label>
        <div className="button-row"><button className="primary" disabled={busy || !calibrateTarget} onClick={() => setCalibrating(calibrateTarget)}>Calibrate</button></div>
      </> : <Calibrate key={calibrating} {...targetOf(calibrating)} done={text => { setCalibrating(""); if (text) setMessage(text); }}/>}
    </Disclosure>}
    <Disclosure title="What you can say" detail="Everything commands can reach. Chain phrases with “and” or “then”.">
      <input aria-label="Filter phrases" value={filter} placeholder="Filter" onChange={e => setFilter(e.target.value)}/>
      <ul className="list phrases">{shown.map((r, i) => <li className="list-item" key={i}><div><p>{r.say}</p><span className="meta">{r.does}</span></div></li>)}</ul>
      {phrases.length > shown.length && <p className="meta">{phrases.length - shown.length} more. Use the filter.</p>}
    </Disclosure>
    {message && <p className="block status-line" role="status">{message}</p>}
  </>;
}
