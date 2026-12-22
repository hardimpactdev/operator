// Screenshots of the keyboard mockup, to check a change before the maintainer sees it.
//
//   node tools/screenshot.mjs [--out <dir>] [--size WxH] <name>=<query> ...
//
// Each <name>=<query> loads /?<query> (for example ready=state=ready or
// all-light=view=all&theme=light) and writes <out>/<name>.png at 2x. Default out:
// /tmp/keyboard-mockup; default size 560x1060 (about T3's browser pane, taller).
import { mkdirSync } from "node:fs";
import { chromium } from "playwright-core";

const args = process.argv.slice(2);
let out = "/tmp/keyboard-mockup";
let [width, height] = [560, 1060];
const shots = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === "--out") out = args[++i];
  else if (args[i] === "--size") [width, height] = args[++i].split("x").map(Number);
  else shots.push(args[i].split(/=(.*)/s).slice(0, 2));
}
const base = process.env.MOCKUP_URL ?? "http://127.0.0.1:5800";
mkdirSync(out, { recursive: true });
const browser = await chromium.launch({ channel: "chrome" });
const page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: 2 });
for (const [name, query] of shots) {
  await page.goto(`${base}/?${query ?? ""}`);
  await page.waitForTimeout(700);
  await page.screenshot({ path: `${out}/${name}.png` });
  console.log(`${out}/${name}.png`);
}
await browser.close();
