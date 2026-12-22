// Measures the keyboard's top spacing in phone screenshots (440 pt wide): iOS's sheet edge, the
// handle (36 × 5 pt capsule at the centre), and the first content below it (words, dividers, keys
// or the dictation bar; for words the top of their letters). Prints, per file, edge→handle and handle→content in points, and FAIL when
// they are not 17 ± 1.5 (17 pt above the handle, 17 pt below it).
//   node spacing.mjs <png>...
import { chromium } from "playwright-core";
import { readFileSync } from "node:fs";
import { basename } from "node:path";

const files = process.argv.slice(2);
const b = await chromium.launch({ channel: "chrome" });
const page = await b.newPage();
let failed = 0;
for (const file of files) {
  const src = readFileSync(file).toString("base64");
  const r = await page.evaluate(async (src) => {
    const img = new Image(); img.src = "data:image/png;base64," + src; await img.decode();
    const c = new OffscreenCanvas(img.width, img.height); const g = c.getContext("2d"); g.drawImage(img, 0, 0);
    const d = g.getImageData(0, 0, img.width, img.height).data;
    const s = img.width / 440, H = img.height / s;
    const px = (x, y) => { const i = (Math.round(y * s) * img.width + Math.round(x * s)) * 4; return [d[i], d[i + 1], d[i + 2]]; };
    const lum = (p) => (p[0] + p[1] + p[2]) / 3;
    const diff = (a, b) => Math.max(Math.abs(a[0] - b[0]), Math.abs(a[1] - b[1]), Math.abs(a[2] - b[2]));
    // The handle: lighter than the sheet at x 205..235, not at 190 and 250, 3.5–7 pt tall.
    let handle = null;
    for (let y = H * 0.4; y < H - 60 && !handle; y += 1 / s) {
      const on = (yy) => [205, 220, 235].every((x) => diff(px(x, yy), px(190, yy)) > 14) && diff(px(250, yy), px(190, yy)) < 8;
      if (!on(y)) continue;
      let y2 = y; while (on(y2 + 1 / s)) y2 += 1 / s;
      const h = y2 - y + 1 / s;
      if (h >= 3.5 && h <= 7) handle = { top: y, bottom: y2 + 1 / s }; else y = y2;
    }
    if (!handle) return { error: "no handle found" };
    // The sheet edge: its 1 pt light top line, the first row up from the handle that is clearly
    // lighter than the sheet just above the handle (the glass shows the app behind it, so the
    // colour above the line is not reliable).
    const ref = lum(px(150, handle.top - 2));
    let edge = null;
    for (let y = handle.top - 2; y > handle.top - 60 && edge === null; y -= 1 / s) {
      if (lum(px(150, y)) - ref > 15 && lum(px(300, y)) - lum(px(300, handle.top - 2)) > 15) {
        edge = y; while (lum(px(150, edge - 1 / s)) - ref > 15) edge -= 1 / s;
      }
    }
    if (edge === null) return { error: "no sheet edge found" };
    // Content: the first row below the handle where any column differs from the sheet there.
    const below = handle.bottom + 1;
    const refRow = []; for (let x = 8; x <= 432; x += 2) refRow.push(px(x, below));
    let content = null;
    for (let y = below; y < H && content === null; y += 1 / s) {
      let k = 0;
      for (let x = 8; x <= 432; x += 2, k++) if (diff(px(x, y), refRow[k]) > 18) { content = y; break; }
    }
    return { edge, top: handle.top, bottom: handle.bottom, content };
  }, src);
  const name = basename(file, ".png");
  if (r.error) { console.log(`${name}: ${r.error}`); failed++; continue; }
  const above = r.top - r.edge, under = r.content - r.bottom;
  const ok = Math.abs(above - 17) <= 1.5 && Math.abs(under - 17) <= 1.5;
  if (!ok) failed++;
  console.log(`${ok ? "ok  " : "FAIL"} ${name}: edge ${r.edge.toFixed(1)}, handle ${r.top.toFixed(1)}–${r.bottom.toFixed(1)}, content ${r.content?.toFixed(1)} → above ${above.toFixed(1)} pt, below ${under.toFixed(1)} pt`);
}
await b.close();
console.log(failed ? `${failed} of ${files.length} off` : `all ${files.length} at 17/17`);
process.exit(failed ? 1 : 0);
