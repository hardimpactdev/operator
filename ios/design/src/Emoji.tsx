import { useEffect, useRef, useState } from "react";
import { Close, DeleteLeft } from "./Icons";

/** The emoji view: the emoji key swaps the key rows for Operator's own emoji grid,
 *  so you stay in this keyboard (a keyboard extension cannot open Apple's emoji keyboard). As on
 *  iOS: sections that scroll sideways, a label per section, and a bar with ABC, the categories and
 *  delete. Tapping an emoji types it and keeps the view open; it moves to the front of Recent. */

type Category = { id: string; label: string; icon: React.ReactNode; emoji: string[] };

// Symbols such as ❤ and ✌ draw as text unless they carry the emoji variation selector.
const asEmoji = (e: string) => (e.length === 1 && e.charCodeAt(0) < 0x3300 ? e + "\uFE0F" : e);
const split = (s: string) => [...new Intl.Segmenter(undefined, { granularity: "grapheme" }).segment(s)].map((x) => asEmoji(x.segment)).filter((x) => x.trim());

const icon = (children: React.ReactNode) => (
  <svg width={19} height={19} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={1.7}
       strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">{children}</svg>
);

/** face.smiling: the emoji key's icon. */
export const Smiley = ({ size = 22 }: { size?: number }) => (
  <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={1.7}
       strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
    <circle cx="12" cy="12" r="9" />
    <path d="M8.2 14.2a4.6 4.6 0 0 0 7.6 0" />
    <circle cx="9" cy="9.8" r="1.1" fill="currentColor" stroke="none" />
    <circle cx="15" cy="9.8" r="1.1" fill="currentColor" stroke="none" />
  </svg>
);

const CATEGORIES: Category[] = [
  { id: "smileys", label: "Smileys & People", icon: <Smiley size={19} />, emoji: split(
    "😀😃😄😁😆😅😂🤣🥲😊😇🙂🙃😉😌😍🥰😘😗😙😚😋😛😝😜🤪🤨🧐🤓😎🥸🤩🥳😏😒😞😔😟😕🙁😣😖😫😩🥺😢😭😤😠😡🤯😳🥵🥶😱😨😰😥😓🤗🤔🫣🤭🫢🤫🤥😶😐😑😬🙄😯😦😧😮😲🥱😴🤤😪😵🤐🥴🤢🤮🤧😷🤒🤕🤑🤠😈👿👻💀👽🤖🎃😺😸😹😻😼😽🙀😿😾👋🤚🖐✋🖖👌🤌🤏✌🤞🫰🤟🤘🤙👈👉👆👇☝👍👎✊👊🤛🤜👏🙌🫶👐🤲🤝🙏💪") },
  { id: "nature", label: "Animals & Nature", icon: icon(<><path d="M12 21c-4-2.5-7-6-7-10a7 7 0 0 1 14 0c0 4-3 7.5-7 10Z" /><path d="M12 21V9" /></>), emoji: split(
    "🐶🐱🐭🐹🐰🦊🐻🐼🐨🐯🦁🐮🐷🐸🐵🙈🙉🙊🐔🐧🐦🐤🦆🦅🦉🦇🐺🐗🐴🦄🐝🪱🐛🦋🐌🐞🐜🪰🐢🐍🦎🐙🦑🦐🦞🦀🐡🐠🐟🐬🐳🐋🦈🐊🐅🐆🦓🦍🐘🦛🦏🐪🦒🦘🐃🐄🐎🐖🐏🐑🦙🐐🦌🐕🐩🐈🐓🦃🦚🦜🦢🕊🐇🦝🦨🦡🦫🦦🦥🐁🐀🐿🦔🌵🎄🌲🌳🌴🪵🌱🌿☘🍀🎍🪴🎋🍃🍂🍁🍄🌾💐🌷🌹🥀🌺🌸🌼🌻🌞🌝🌛🌜🌚🌕🌙🌎🪐💫⭐🌟✨⚡🔥🌈☀🌤⛅🌧⛈🌩❄☃⛄🌬💨💧💦🌊") },
  { id: "food", label: "Food & Drink", icon: icon(<><path d="M5 9h12v4a6 6 0 0 1-12 0Z" /><path d="M17 10h1.5a2.5 2.5 0 0 1 0 5H17M8 3v3M12 3v3" /></>), emoji: split(
    "🍏🍎🍐🍊🍋🍌🍉🍇🍓🫐🍈🍒🍑🥭🍍🥥🥝🍅🍆🥑🥦🥬🥒🌶🫑🌽🥕🧄🧅🥔🍠🥐🥯🍞🥖🥨🧀🥚🍳🧈🥞🧇🥓🥩🍗🍖🌭🍔🍟🍕🥪🥙🧆🌮🌯🥗🥘🍝🍜🍲🍛🍣🍱🥟🍤🍙🍚🍘🍥🥠🍢🍡🍧🍨🍦🥧🧁🍰🎂🍮🍭🍬🍫🍿🍩🍪🌰🥜🍯🥛🍼☕🍵🧃🥤🧋🍶🍺🍻🥂🍷🥃🍸🍹🧉🍾🧊🥄🍴🍽") },
  { id: "activity", label: "Activity", icon: icon(<><circle cx="12" cy="12" r="9" /><path d="M3.5 9.5c3 1 6 .5 8.5-2M20.5 14.5c-3-1-6-.5-8.5 2M7.5 4.5c2.5 4 3.5 10.5 1.5 15.5M16.5 19.5c-2.5-4-3.5-10.5-1.5-15.5" /></>), emoji: split(
    "⚽🏀🏈⚾🥎🎾🏐🏉🥏🎱🪀🏓🏸🏒🏑🥍🏏🪃🥅⛳🪁🏹🎣🤿🥊🥋🎽🛹🛼🛷⛸🥌🎿⛷🏂🪂🏋🤸⛹🤺🤾🏌🏇🧘🏄🏊🤽🚣🧗🚵🚴🏆🥇🥈🥉🏅🎖🏵🎗🎫🎟🎪🤹🎭🩰🎨🎬🎤🎧🎼🎹🥁🪘🎷🎺🪗🎸🪕🎻🎲♟🎯🎳🎮🎰🧩") },
  { id: "travel", label: "Travel & Places", icon: icon(<><path d="M5 16V11l2-5h10l2 5v5Z" /><path d="M5 11h14M7.5 19v-3M16.5 19v-3" /><circle cx="8" cy="13.5" r=".6" fill="currentColor" /><circle cx="16" cy="13.5" r=".6" fill="currentColor" /></>), emoji: split(
    "🚗🚕🚙🚌🚎🏎🚓🚑🚒🚐🛻🚚🚛🚜🦯🦽🦼🛴🚲🛵🏍🛺🚨🚔🚍🚘🚖🚡🚠🚟🚃🚋🚞🚝🚄🚅🚈🚂🚆🚇🚊🚉✈🛫🛬🛩💺🛰🚀🛸🚁🛶⛵🚤🛥🛳⛴🚢⚓⛽🚧🚦🚥🚏🗺🗿🗽🗼🏰🏯🏟🎡🎢🎠⛲⛱🏖🏝🏜🌋⛰🏔🗻🏕⛺🏠🏡🏘🏚🏗🏭🏢🏬🏣🏤🏥🏦🏨🏪🏫🏩💒🏛⛪🕌🕍🛕🕋⛩🛤🛣🗾🎑🏞🌅🌄🌠🎇🎆🌇🌆🏙🌃🌌🌉🌁") },
  { id: "objects", label: "Objects", icon: icon(<><path d="M9 18h6M10 21h4" /><path d="M12 3a6 6 0 0 0-3.5 10.9c.6.4 1 1.2 1 2.1h5c0-.9.4-1.7 1-2.1A6 6 0 0 0 12 3Z" /></>), emoji: split(
    "⌚📱📲💻⌨🖥🖨🖱🖲🕹🗜💽💾💿📀📼📷📸📹🎥📽🎞📞☎📟📠📺📻🎙🎚🎛🧭⏱⏲⏰🕰⌛⏳📡🔋🔌💡🔦🕯🪔🧯🛢💸💵💴💶💷🪙💰💳💎⚖🪜🧰🪛🔧🔨⚒🛠⛏🪚🔩⚙🪤🧱⛓🧲🔫💣🧨🪓🔪🗡⚔🛡🚬⚰🪦⚱🏺🔮📿🧿💈⚗🔭🔬🕳🩹🩺💊💉🩸🧬🦠🧫🧪🌡🧹🪠🧺🧻🚽🚰🚿🛁🛀🧼🪥🪒🧽🪣🧴🛎🔑🗝🚪🪑🛋🛏🛌🧸🪆🖼🪞🪟🛍🛒🎁🎈🎏🎀🪄🪅🎊🎉🎎🏮🎐🧧✉📩📨📧💌📥📤📦🏷🪧📪📫📬📭📮📯📜📃📄📑🧾📊📈📉🗒🗓📆📅🗑📇🗃🗳🗄📋📁📂🗂🗞📰📓📔📒📕📗📘📙📚📖🔖🧷🔗📎🖇📐📏🧮📌📍✂🖊🖋✒🖌🖍📝✏🔍🔎🔏🔐🔒🔓") },
  { id: "symbols", label: "Symbols", icon: icon(<path d="M12 20s-7.5-4.6-7.5-10A4.5 4.5 0 0 1 12 7.3 4.5 4.5 0 0 1 19.5 10c0 5.4-7.5 10-7.5 10Z" />), emoji: split(
    "❤🧡💛💚💙💜🖤🤍🤎💔❣💕💞💓💗💖💘💝💟☮✝☪🕉☸✡🔯🕎☯☦🛐⛎♈♉♊♋♌♍♎♏♐♑♒♓🆔⚛🉑☢☣📴📳🈶🈚🈸🈺🈷✴🆚💮🉐㊙㊗🈴🈵🈹🈲🅰🅱🆎🆑🅾🆘❌⭕🛑⛔📛🚫💯💢♨🚷🚯🚳🚱🔞📵🚭❗❕❓❔‼⁉🔅🔆〽⚠🚸🔱⚜🔰♻✅🈯💹❇✳❎🌐💠Ⓜ🌀💤🏧🚾♿🅿🛗🈳🈂🛂🛃🛄🛅🚹🚺🚼⚧🚻🚮🎦📶🈁🔣ℹ🔤🔡🔠🆖🆗🆙🆒🆕🆓0️⃣1️⃣2️⃣3️⃣4️⃣5️⃣6️⃣7️⃣8️⃣9️⃣🔟🔢#️⃣*️⃣⏏▶⏸⏯⏹⏺⏭⏮⏩⏪⏫⏬◀🔼🔽➡⬅⬆⬇↗↘↙↖↕↔↪↩⤴⤵🔀🔁🔂🔄🔃🎵🎶➕➖➗✖🟰♾💲💱™©®〰➰➿🔚🔙🔛🔝🔜✔☑🔘🔴🟠🟡🟢🔵🟣⚫⚪🟤🔺🔻🔸🔹🔶🔷🔳🔲▪▫◾◽◼◻🟥🟧🟨🟩🟦🟪⬛⬜🟫🔈🔇🔉🔊🔔🔕📣📢💬💭🗯♠♣♥♦🃏🎴🀄🕐🕑🕒🕓🕔🕕🕖🕗🕘🕙🕚🕛") },
  { id: "flags", label: "Flags", icon: icon(<><path d="M5 21V4" /><path d="M5 4h11l-2 4 2 4H5" /></>), emoji: split(
    "🏳🏴🏁🚩🏳️‍🌈🏳️‍⚧️🇳🇱🇧🇪🇩🇪🇫🇷🇬🇧🇺🇸🇪🇸🇮🇹🇵🇹🇨🇭🇦🇹🇩🇰🇸🇪🇳🇴🇫🇮🇮🇪🇵🇱🇨🇿🇬🇷🇹🇷🇺🇦🇨🇦🇲🇽🇧🇷🇦🇷🇯🇵🇰🇷🇨🇳🇮🇳🇦🇺🇳🇿🇿🇦🇪🇺🇺🇳") },
];

export const RECENT_START = split("😂❤👍🙏😊😍🔥🎉😅🙌👌😘🤔😭✅👀");
/** An emoji moves to the front of Frequently Used when it is typed. */
export const bump = (recent: string[], e: string) => [e, ...recent.filter((x) => x !== e)].slice(0, 32);
const clockIcon = icon(<><circle cx="12" cy="12" r="9" /><path d="M12 7v5l3 2" /></>);

export function EmojiPanel({ recent, onEmoji, onDelete, onClose }: { recent: string[]; onEmoji: (e: string) => void; onDelete: () => void; onClose: () => void }) {
  const [active, setActive] = useState("recent");
  const scroller = useRef<HTMLDivElement>(null);
  const sections = [{ id: "recent", label: "Frequently Used", icon: clockIcon, emoji: recent }, ...CATEGORIES];

  const pick = onEmoji;
  const jump = (id: string) => {
    const el = scroller.current?.querySelector<HTMLElement>(`[data-section="${id}"]`);
    if (el && scroller.current) scroller.current.scrollTo({ left: el.offsetLeft - scroller.current.offsetLeft });
    setActive(id);
  };
  // The category under the left edge is the active one, as on iOS.
  const onScroll = () => {
    const s = scroller.current; if (!s) return;
    let current = "recent";
    for (const el of s.querySelectorAll<HTMLElement>("[data-section]")) {
      if (el.offsetLeft - s.offsetLeft <= s.scrollLeft + 40) current = el.dataset.section!;
    }
    setActive(current);
  };

  return (
    <div className="emoji-panel" data-annotate="emoji view">
      <div className="emoji-scroll" ref={scroller} onScroll={onScroll} onWheel={(e) => {
        // A mouse wheel scrolls sideways here, as a swipe does on the phone.
        if (scroller.current && Math.abs(e.deltaY) > Math.abs(e.deltaX)) scroller.current.scrollLeft += e.deltaY;
      }}>
        {sections.map((s) => (
          <section key={s.id} data-section={s.id} className="emoji-section">
            <h4>{s.label}</h4>
            <div className="emoji-grid">
              {s.emoji.map((e, i) => <button key={e + i} onClick={() => pick(e)}>{e}</button>)}
            </div>
          </section>
        ))}
      </div>
      <div className="emoji-bar" data-annotate="emoji bar (ABC, categories, delete)">
        <button className="emoji-abc" onClick={onClose}>ABC</button>
        <div className="emoji-cats">
          {sections.map((s) => (
            <button key={s.id} data-active={active === s.id} onClick={() => jump(s.id)} aria-label={s.label}>{s.icon}</button>
          ))}
        </div>
        <button className="emoji-delete" onClick={onDelete} aria-label="Delete"><DeleteLeft size={21} /></button>
      </div>
    </div>
  );
}

/* Search: as on iOS, the emoji view's top bar is a search field; tapping it brings
   the letters back with a row of results above them. Names and keywords come from Unicode's CLDR
   (emojibase-data) in Dutch and English, the languages the keyboard follows. Apple's dictation
   cannot fill a field the keyboard draws (its mic types into the app); Operator's record key in the
   bottom row does: say a word, it becomes the query. */

type Entry = { e: string; label: string[]; tags: string[]; order: number };
let index: Promise<Entry[]> | null = null;
const words = (s: string) => s.toLowerCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "").split(/[^\p{L}\p{N}]+/u).filter(Boolean);

function loadIndex() {
  index ??= Promise.all([import("emojibase-data/nl/compact.json"), import("emojibase-data/en/compact.json")]).then(([nl, en]) => {
    const byEmoji = new Map<string, Entry>();
    for (const list of [nl.default, en.default]) {
      for (const d of list as { unicode: string; hexcode?: string; label: string; tags?: string[]; group?: number; order?: number }[]) {
        if (d.group === undefined || d.group === 2) continue;  // regional letters, skin tone parts
        const entry = byEmoji.get(d.hexcode ?? d.unicode) ?? { e: d.unicode, label: [], tags: [], order: d.order ?? 1e6 };
        entry.label.push(...words(d.label));
        for (const t of d.tags ?? []) entry.tags.push(...words(t));
        byEmoji.set(d.hexcode ?? d.unicode, entry);
      }
    }
    return [...byEmoji.values()];
  });
  return index;
}

/** Every query word must start a name or keyword word; whole words and names rank first, then
 *  Frequently Used ("hart": ❤️ before 💘), then short names ("rood hart" before "hart met pijl"). */
export async function searchEmoji(query: string, recent: string[] = []): Promise<string[]> {
  const q = words(query);
  if (!q.length) return [];
  const scored: [number, Entry][] = [];
  for (const entry of await loadIndex()) {
    let score = 0;
    for (const w of q) {
      const s = entry.label.includes(w) ? 4 : entry.tags.includes(w) ? 3 : entry.label.some((x) => x.startsWith(w)) ? 2 : entry.tags.some((x) => x.startsWith(w)) ? 1 : 0;
      if (!s) { score = 0; break; }
      score += s;
    }
    if (score) scored.push([score, entry]);
  }
  const rank = (e: string) => { const i = recent.indexOf(e); return i < 0 ? 99 : i; };
  return scored.sort((a, b) => b[0] - a[0] || rank(a[1].e) - rank(b[1].e) || a[1].label.length - b[1].label.length || a[1].order - b[1].order).map(([, x]) => x.e).slice(0, 60);
}

const Magnifier = () => (
  <svg width={17} height={17} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={2} strokeLinecap="round" aria-hidden="true">
    <circle cx="10.5" cy="10.5" r="6.5" /><path d="m15.5 15.5 5 5" />
  </svg>
);

/** The search field in the emoji view's top bar. While searching, the solid circle X on the right
 *  dismisses the search and returns to the emoji grid. */
export function EmojiSearchField({ query, searching, listening, onOpen, onDismiss }:
  { query: string; searching: boolean; listening: boolean; onOpen: () => void; onDismiss: () => void }) {
  return (
    <div className="emoji-search" data-annotate="emoji search field">
      <div className="emoji-search-field" data-active={searching} data-listening={listening} onClick={onOpen}>
        <Magnifier />
        <span className="emoji-search-text">
          {listening ? <><span className="rec-dot" />Listening…</> : query ? query : <span className="emoji-search-placeholder">Search emoji</span>}
          {searching && !listening && <span className="caret" />}
        </span>
        {searching && <button className="emoji-search-dismiss" onClick={(e) => { e.stopPropagation(); onDismiss(); }} aria-label="Dismiss search"><Close size={11} /></button>}
      </div>
    </div>
  );
}

/** The results above the letters while searching; Frequently Used before anything is typed. */
export function EmojiResults({ query, recent, onPick }: { query: string; recent: string[]; onPick: (e: string) => void }) {
  const [results, setResults] = useState<string[] | null>(null);
  useEffect(() => {
    let current = true;
    if (!query.trim()) { setResults(null); return; }
    searchEmoji(query, recent).then((r) => { if (current) setResults(r); });
    return () => { current = false; };
  }, [query]);  // not on recent: a picked emoji should not jump to the front while you look
  const list = results ?? recent;
  return (
    <div className="emoji-results" data-annotate="emoji results">
      {list.length ? list.map((e, i) => <button key={e + i} onClick={() => onPick(e)}>{e}</button>)
        : <span className="emoji-results-none">No emoji for “{query.trim()}”</span>}
    </div>
  );
}
