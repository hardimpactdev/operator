// Measures where a key's ink sits (points above and below) from a 3x screenshot.
// Ink above/below for keys: node tools/_ink.mjs <query> <selector>...
import { chromium } from "playwright-core";
const [query, ...sels] = process.argv.slice(2);
const b = await chromium.launch({ channel: "chrome" });
const p = await b.newPage({ viewport: { width: 560, height: 1060 }, deviceScaleFactor: 3 });
await p.goto(`${process.env.MOCKUP_URL ?? "http://127.0.0.1:5800"}/?${query}`); await p.waitForTimeout(600);
const q = await b.newPage();
for (const sel of sels) {
  const shot = (await p.locator(sel).first().screenshot()).toString("base64");
  console.log(sel.padEnd(34), await q.evaluate(async (src) => {
    const s = 3, img = new Image(); img.src = "data:image/png;base64," + src; await img.decode();
    const c = new OffscreenCanvas(img.width, img.height); const g = c.getContext("2d"); g.drawImage(img, 0, 0);
    const d = g.getImageData(0, 0, img.width, img.height).data;
    const lum = (x, y) => { const i = (y * img.width + x) * 4; return d[i] + d[i + 1] + d[i + 2]; };
    const bg = lum(Math.floor(img.width / 2), 3 * s);
    let top = -1, bottom = -1;
    for (let y = 2 * s; y < img.height - 2 * s; y++) {
      let ink = false;
      for (let x = Math.floor(img.width * 0.2); x < img.width * 0.8; x++) if (lum(x, y) - bg > 90) { ink = true; break; }
      if (ink) { if (top < 0) top = y; bottom = y; }
    }
    return `above ${(top / s).toFixed(1)}  below ${((img.height - bottom - 1) / s).toFixed(1)}`;
  }, shot));
}
await b.close();
