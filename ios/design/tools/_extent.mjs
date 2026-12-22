// Vertical and horizontal extent of non-background pixels in a box: node _extent.mjs file x0 y0 x1 y1 [threshold]
import { chromium } from "playwright-core";
import { readFileSync } from "node:fs";
const [file, x0, y0, x1, y1, th = "12"] = process.argv.slice(2);
const src = readFileSync(file).toString("base64");
const b = await chromium.launch({ channel: "chrome" });
const q = await b.newPage();
console.log(await q.evaluate(async ([src, x0, y0, x1, y1, th]) => {
  const img = new Image(); img.src = "data:image/png;base64," + src; await img.decode();
  const c = new OffscreenCanvas(img.width, img.height); const g = c.getContext("2d"); g.drawImage(img, 0, 0);
  const d = g.getImageData(0, 0, img.width, img.height).data;
  const s = img.width / 440;
  const lum = (x, y) => { const i = (y * img.width + x) * 4; return (d[i] + d[i + 1] + d[i + 2]) / 3; };
  const bg = lum(Math.round(x0 * s), Math.round(y0 * s));
  let top = 1e9, bottom = -1, left = 1e9, right = -1;
  for (let y = Math.round(y0 * s); y < Math.round(y1 * s); y++)
    for (let x = Math.round(x0 * s); x < Math.round(x1 * s); x++)
      if (Math.abs(lum(x, y) - bg) > th) { top = Math.min(top, y); bottom = Math.max(bottom, y); left = Math.min(left, x); right = Math.max(right, x); }
  return { bg: Math.round(bg), top: (top / s).toFixed(1), bottom: ((bottom + 1) / s).toFixed(1), height: ((bottom + 1 - top) / s).toFixed(1), left: (left / s).toFixed(1), width: ((right + 1 - left) / s).toFixed(1) };
}, [src, +x0, +y0, +x1, +y1, +th]));
await b.close();
