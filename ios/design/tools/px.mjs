import { chromium } from "playwright-core";
import { readFileSync } from "node:fs";
const [file, ...pts] = process.argv.slice(2);
const src = readFileSync(file).toString("base64");
const b = await chromium.launch({ channel: "chrome" }); const q = await b.newPage();
console.log(await q.evaluate(async ([src, pts]) => {
  const img = new Image(); img.src = "data:image/png;base64," + src; await img.decode();
  const c = new OffscreenCanvas(img.width, img.height); const g = c.getContext("2d"); g.drawImage(img, 0, 0);
  const s = img.width / 440;
  return pts.map(p => { const [x, y] = p.split(",").map(Number); const d = g.getImageData(Math.round(x*s), Math.round(y*s), 1, 1).data; return `${p}: ${d[0]},${d[1]},${d[2]}`; }).join("\n");
}, [src, pts]));
await b.close();
