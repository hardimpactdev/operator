import { useEffect, useState } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { AppWindow } from "lucide-react";
import annotatorMark from "./annotator-icon-small.svg";
const isAnnotator = (id?: string, name?: string) => {
  const key = id?.trim().toLowerCase() ?? "";
  return key === "com.nckrtl.annotator" || key.startsWith("com.nckrtl.annotator.") ||
    ["annotator", "annotatornative", "annotator native"].includes(name?.trim().toLowerCase() ?? "");
};
type Icon = { name: string; url?: string };
const cache = new Map<string, Promise<Icon>>();
/** Icons already fetched: a list that mounts again shows them at once, without the placeholder. */
const resolved = new Map<string, Icon>();
function lookup(id: string, name: string) {
  if (!cache.has(id)) cache.set(id, (isTauri() ? invoke<Icon>("routine_app_icon", {appId:id}).catch(() => ({name})) : Promise.resolve({name})).then(icon => { resolved.set(id, icon); return icon; }));
  return cache.get(id)!;
}
export function AppIcon({appId, name}: {appId?: string; name: string}) {
  const [icon,setIcon] = useState<Icon>(() => (appId && resolved.get(appId)) || {name});
  useEffect(() => {
    const known = appId ? resolved.get(appId) : undefined;
    // Unchanged state is kept as is, so a mount does not render twice.
    setIcon(current => known ?? (current.name === name && !current.url ? current : {name}));
    if (isAnnotator(appId, name) || known || !appId) return;
    let active=true;
    void lookup(appId,name).then(value=>{if(active)setIcon(value);});
    return ()=>{active=false;};
  },[appId,name]);
  return <span className="app-icon" title={icon.name} role="img" aria-label={icon.name}>{isAnnotator(appId, name) ? <span aria-hidden="true" style={{width: "100%", height: "100%", backgroundColor: "currentColor", mask: `url(${annotatorMark}) center / contain no-repeat`}}/> : icon.url ? <img src={icon.url} alt=""/> : <AppWindow size={14} aria-hidden="true"/>}</span>;
}
