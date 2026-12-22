import { useEffect, useState } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { savedRuns, type Run } from "../transcripts";
import { TranscriptList } from "../TranscriptList";
import { CommandHistory } from "../routines/CommandHistory";
import { readHistory } from "../routines/history";
import { lastActivity, type ActivityMode } from "../activity";
import { MoreMenu, Segmented } from "../ui";
import { productName } from "../product";
const desktop = isTauri();
export default function History() {
  const [runs,setRuns] = useState<Run[]>(savedRuns);
  // Open the last recording mode.
  const [tab,setTab] = useState<ActivityMode>(() => lastActivity());
  const [commandIds,setCommandIds] = useState(() => new Set(readHistory().map(r=>r.id)));
  useEffect(() => {
    let disposed = false;
    const stops: (()=>void)[]=[];
    const retain = (stop:()=>void) => {if(disposed)stop();else stops.push(stop);};
    const refresh = () => {setRuns(savedRuns());setCommandIds(new Set(readHistory().map(r=>r.id)));};
    const open = () => {refresh();setTab(lastActivity());};
    // Only the keys this panel shows; the main window writes others (settings, dictionary) too.
    const onStorage = (event: StorageEvent) => {
      if (event.key === null || event.key === "operator.runs" || event.key === "operator.commandHistory.v1") refresh();
      if (event.key === "operator.lastActivity") setTab(lastActivity());
    };
    const onKey = (event: KeyboardEvent) => {
      if(event.defaultPrevented) return;
      if(event.key === "Escape" && desktop)void invoke("hide_history");
      if(event.metaKey && event.key === "," && desktop){event.preventDefault();void invoke("show_main",{settings:true});}
      if(event.metaKey && event.key.toLowerCase() === "q" && desktop){event.preventDefault();void invoke("quit_app");}
    };
    window.addEventListener("storage",onStorage);window.addEventListener("keydown",onKey);
    if(desktop) {
      void listen<Run[]>("transcripts",event=>setRuns(event.payload)).then(retain);
      void listen("routine-history",refresh).then(retain);
      void listen<ActivityMode>("operator-activity",event=>setTab(event.payload)).then(retain);
      void listen("history-opened",open).then(retain);
      void getCurrentWindow().onFocusChanged(({payload})=>{if(payload)open();}).then(retain);
    }
    return ()=>{disposed=true;stops.forEach(stop=>stop());window.removeEventListener("storage",onStorage);window.removeEventListener("keydown",onKey);};
  },[]);
  async function copy(text: string) {
    if(desktop) await invoke("send",{engine:"native",command:{action:"copy",text}});
    else await navigator.clipboard.writeText(text);
  }
  const transcriptions = runs.filter(run=>run.mode!=="routine" && !commandIds.has(run.id));
  return <main className="panel">
    <header className="panel-header">
      <Segmented label="History views" value={tab} onChange={setTab} options={[["transcriptions", "Transcriptions"], ["routines", "Commands"]]}/>
      <MoreMenu label="More" items={[
        { label: `Open ${productName}`, onSelect: () => void invoke("show_main") },
        { label: "Settings…", shortcut: "⌘,", onSelect: () => void invoke("show_main", { settings: true }) },
        { label: `Quit ${productName}`, shortcut: "⌘Q", separator: true, onSelect: () => void invoke("quit_app") },
      ]}/>
    </header>
    <section className="scroll" aria-label={tab === "routines" ? "Commands" : "Transcriptions"}>
      {tab === "routines" ? <CommandHistory copy={text=>void copy(text)}/> : <TranscriptList runs={transcriptions} copy={text=>void copy(text)}/>}
    </section>
  </main>;
}
