import { useEffect, useState } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { Disclosure, Row } from "./ui";
import { productName } from "./product";
// docs/privacy.md, the privacy statement, bundled as text (Vite and bun both read `?raw`).
import privacy from "../docs/privacy.md?raw";
type Build = { product: string; version: string; commit: string; date: string };
/** docs/privacy.md as paragraphs and list items; `**bold**` is the only inline markup. The title line is dropped. */
function Markdown({ text }: { text: string }) {
  const inline = (line: string) => line.split(/\*\*(.+?)\*\*/).map((part, i) => i % 2 ? <strong key={i}>{part}</strong> : part);
  const blocks = text.trim().split(/\n\s*\n/).filter(block => !block.startsWith("# "));
  return <div className="privacy">{blocks.map((block, i) => block.startsWith("- ")
    ? <ul key={i}>{block.split(/\n(?=- )/).map((item, j) => <li key={j}>{inline(item.slice(2))}</li>)}</ul>
    : <p key={i}>{inline(block)}</p>)}</div>;
}

/** Settings → About: version and build, links, the privacy statement (docs/privacy.md) and the
 * third-party notices (scripts/notices.py). */
export function About({ server }: { server?: string } = {}) {
  const [build, setBuild] = useState<Build>();
  const [notices, setNotices] = useState<string>();
  useEffect(() => { if (isTauri()) void invoke<Build>("build_info").then(setBuild).catch(() => {}); }, []);
  function loadNotices(open: boolean) {
    if (open && notices === undefined) void fetch("/third-party-notices.txt").then(r => r.text()).then(setNotices).catch(() => setNotices("The notices could not be loaded."));
  }
  const open = (link: string) => void invoke("open_about_link", { link }).catch(() => {});
  return <>
    <Row as="div" title={productName} detail={build?.version ? `Version ${build.version} · build ${build.commit}, ${build.date}` : "Version unknown"}/>
    <Row as="div" title="Source code" detail="github.com/nckrtl/operator"><button onClick={() => open("source")}>Open</button><button onClick={() => open("issues")}>Report a problem</button></Row>
    <Disclosure title="Privacy" detail={server
      ? `Recordings and text go to your Operator server (${server}) to be transcribed, and stay on this Mac when it cannot be reached. Signed-in transcripts and Dictionary words sync there. No audio stored by this app.`
      : "Speech stays on this Mac. No audio stored, no account, no analytics. The internet is used only to download the models."}>
      <Markdown text={privacy}/>
    </Disclosure>
    <Disclosure title="Third-party notices" detail="Cohere Transcribe, Whisper, MLX, Silero VAD, Qwen, wordfreq (CC BY-SA 4.0), Tauri and the other software Operator is built with, with their licenses." onToggle={loadNotices}>
      <textarea aria-label="Third-party notices" className="notices" readOnly rows={14} value={notices ?? "Loading…"}/>
    </Disclosure>
  </>;
}
