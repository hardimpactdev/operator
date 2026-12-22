import { chromium } from "playwright-core";
import { readFileSync } from "node:fs";
const [file, xpt, y0, y1] = process.argv.slice(2);
const src = readFileSync(file).toString("base64");
const b = await chromium.launch({ channel: "chrome" });
const q = await b.newPage();
console.log(await q.evaluate(async ([src, xpt, y0, y1]) => {
  const img = new Image(); img.src = "data:image/png;base64," + src; await img.decode();
  const c = new OffscreenCanvas(img.width, img.height); const g = c.getContext("2d"); g.drawImage(img, 0, 0);
  const d = g.getImageData(0, 0, img.width, img.height).data;
  const s = img.width / 440, x = Math.round(xpt * s);
  const out = []; let prev = -99;
  for (let y = Math.round(y0 * s); y < Math.round(y1 * s); y++) {
    const i = (y * img.width + x) * 4, l = Math.round((d[i] + d[i + 1] + d[i + 2]) / 3);
    if (Math.abs(l - prev) > 6) { out.push(`${(y / s).toFixed(1)}:${l}`); prev = l; }
  }
  return out.join("  ");
}, [src, +xpt, +y0, +y1]));
await b.close();
