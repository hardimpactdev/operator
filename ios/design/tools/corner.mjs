import { chromium } from "playwright-core";
import { readFileSync } from "node:fs";
const [file, ...rects] = process.argv.slice(2);
const src = readFileSync(file).toString("base64");
const b = await chromium.launch({ channel: "chrome" }); const q = await b.newPage();
console.log(await q.evaluate(async ([src, rects]) => {
  const img = new Image(); img.src = "data:image/png;base64," + src; await img.decode();
  const c = new OffscreenCanvas(img.width, img.height); const g = c.getContext("2d"); g.drawImage(img, 0, 0);
  const s = img.width / 440;
  return rects.map(r => { const [name, right, top] = r.split(","); const R = +right, T = +top;
    const bg = g.getImageData(Math.round((R-16)*s), Math.round((T+16)*s), 1, 1).data;
    let sx=0, sy=0, n=0, minx=1e9,maxx=-1,miny=1e9,maxy=-1;
    for (let y = T+1; y < T+12; y += 1/s) for (let x = R-12; x < R-1; x += 1/s) {
      const d = g.getImageData(Math.round(x*s), Math.round(y*s), 1, 1).data;
      if (Math.max(Math.abs(d[0]-bg[0]),Math.abs(d[1]-bg[1]),Math.abs(d[2]-bg[2])) > 40) { sx+=x; sy+=y; n++; minx=Math.min(minx,x);maxx=Math.max(maxx,x);miny=Math.min(miny,y);maxy=Math.max(maxy,y); }
    }
    return `${name}: centre ${(R - sx/n).toFixed(1)} from right, ${(sy/n - T).toFixed(1)} from top; box x ${(R-maxx).toFixed(1)}–${(R-minx).toFixed(1)} y ${(miny-T).toFixed(1)}–${(maxy-T).toFixed(1)}`; }).join("\n");
}, [src, rects]));
await b.close();
