// Screenshot of the Island simulator (?island) with the synthetic clip running, to check the
// page renders, the knobs work and the bars move, without a microphone.
//
//   node tools/island-shot.mjs [--out <dir>] [--size WxH]
//
// Writes <out>/island-sim.png at 2x after a few seconds of synthetic speech, and prints what the
// bars did. Default out: tools/out (git-ignored). MOCKUP_URL defaults to http://127.0.0.1:5800.
import { mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { chromium } from "playwright-core";

const args = process.argv.slice(2);
let out = join(dirname(fileURLToPath(import.meta.url)), "out");
let [width, height] = [1500, 1180];
for (let i = 0; i < args.length; i++) {
  if (args[i] === "--out") out = args[++i];
  else if (args[i] === "--size") [width, height] = args[++i].split("x").map(Number);
}
const base = process.env.MOCKUP_URL ?? "http://127.0.0.1:5800";
mkdirSync(out, { recursive: true });
const browser = await chromium.launch({ channel: "chrome", args: ["--autoplay-policy=no-user-gesture-required", "--use-fake-ui-for-media-stream", "--use-fake-device-for-media-stream"] });
const page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: 2 });
page.on("pageerror", (e) => console.error("page error:", e.message));
await page.goto(`${base}/?island&source=synthetic&autostart=1`);
await page.waitForSelector(".di-pill .bar");
// Sample the lock-screen bar heights over time: they must change while the clip plays.
const heights = async () => page.$$eval(".wave-pill .bar", (bars) => bars.map((b) => Math.round(parseFloat(getComputedStyle(b).height) * 10) / 10));
const samples = [];
for (let i = 0; i < 12; i++) { samples.push(await heights()); await page.waitForTimeout(250); }
const moved = samples.some((s, i) => i > 0 && s.some((h, j) => h !== samples[i - 1][j]));
console.log(moved ? "bars moved" : "bars did NOT move", JSON.stringify(samples[samples.length - 1]));
// Publishes in the last second: at most the rate (4/s), and 4 while the clip speaks.
const lastSecond = async () => Number((await page.$eval(".stat.publish b", (b) => b.textContent)).match(/\d+/)[0]);
const counts = [];
for (let i = 0; i < 16; i++) { counts.push(await lastSecond()); await page.waitForTimeout(250); }
console.log("publishes in the last second, sampled every 250 ms:", counts.join(" "), "max", Math.max(...counts));
const paced = Math.max(...counts) === 4;
// A knob: lower the rate and check the interval readout follows.
await page.selectOption(".island-knobs select >> nth=0", "2");
await page.waitForTimeout(300);
console.log("interval after rate 2/s:", await page.$eval(".stat b", (b) => b.textContent, ));
const stats = await page.$$eval(".stat", (els) => els.map((e) => e.textContent));
console.log(stats.join(" | "));
await page.selectOption(".island-knobs select >> nth=0", "4");
await page.waitForTimeout(1500);
const file = `${out}/island-sim.png`;
await page.screenshot({ path: file });
console.log(file);
await browser.close();
process.exit(moved && paced ? 0 : 1);
