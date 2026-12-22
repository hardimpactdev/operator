import { chromium } from "playwright-core";
const b = await chromium.launch({ channel: "chrome" });
const p = await b.newPage({ viewport: { width: 560, height: 1060 } });
for (const q of ["state=ready", "mode=minimal"]) {
  await p.goto((process.env.MOCKUP_URL ?? "http://127.0.0.1:5800") + "/?" + q); await p.waitForTimeout(800);
  const r = await p.evaluate(() => {
    const top = document.querySelector(".sheet").getBoundingClientRect().top;
    const y = (s) => { const e = document.querySelector(s); if (!e) return null; const r = e.getBoundingClientRect(); return [+(r.top - top).toFixed(1), +(r.bottom - top).toFixed(1)]; };
    const k = document.querySelector(".k2"); const cs = k && getComputedStyle(k);
    return { handle: y(".handle span"), strip: y(".strip"), word: y(".strip button, .strip span"), key: y(".row .k2"), bar: y(".dictation-bar"), keyBg: cs?.backgroundColor, radius: cs?.borderRadius };
  });
  console.log(q, JSON.stringify(r));
}
await b.close();
