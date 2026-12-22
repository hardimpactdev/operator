import { chromium } from "playwright-core";
import { readFileSync } from "node:fs";
const [file, ypt, x0, x1] = process.argv.slice(2);
const src = readFileSync(file).toString("base64");
const b = await chromium.launch({ channel: "chrome" });
const q = await b.newPage();
console.log(await q.evaluate(async ([src, ypt, x0, x1]) => {
  const img = new Image(); img.src = "data:image/png;base64," + src; await img.decode();
  const c = new OffscreenCanvas(img.width, img.height); const g = c.getContext("2d"); g.drawImage(img, 0, 0);
  const d = g.getImageData(0, 0, img.width, img.height).data;
  const s = img.width / 440, y = Math.round(ypt * s);
  const out = []; let prev = -99;
  for (let x = Math.round(x0 * s); x < Math.round(x1 * s); x++) {
    const i = (y * img.width + x) * 4, l = Math.round((d[i] + d[i + 1] + d[i + 2]) / 3);
    if (Math.abs(l - prev) > 4) { out.push(`${(x / s).toFixed(2)}:${l}`); prev = l; }
  }
  return out.join("  ");
}, [src, +ypt, +x0, +x1]));
await b.close();
