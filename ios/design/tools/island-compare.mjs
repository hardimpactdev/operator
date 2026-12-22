// Scores every preset of the Island simulator on the synthetic clip: the similarity readout
// (correlation and lag of the centre bar against the reference engine over the last 5 s).
//
//   node tools/island-compare.mjs
import { chromium } from "playwright-core";

const base = process.env.MOCKUP_URL ?? "http://127.0.0.1:5800";
const browser = await chromium.launch({ channel: "chrome", args: ["--autoplay-policy=no-user-gesture-required"] });
const page = await browser.newPage({ viewport: { width: 1500, height: 1200 } });
page.on("pageerror", (e) => console.error("page error:", e.message));
for (const preset of (process.env.PRESETS ?? "Nick1,b27,MacA,MacB,MacC,MacD").split(",")) {
  await page.goto(`${base}/?island&source=synthetic&autostart=1&preset=${preset}`);
  await page.waitForSelector(".di-pill .bar");
  const scores = [];
  for (let i = 0; i < 5; i++) {
    await page.waitForTimeout(1200);
    scores.push(await page.$$eval(".stat", (els) => els.map((e) => e.textContent).find((t) => t.startsWith("Similarity")).replace("Similarity to reference (centre bar, 5 s)", "")));
  }
  const pace = await page.$eval(".stat.publish b", (b) => b.textContent);
  console.log(`${preset.padEnd(8)} ${scores.join(" | ")}  (${pace})`);
}
await browser.close();
