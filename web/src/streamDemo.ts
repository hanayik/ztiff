/**
 * Minimal, framework-free demo of zig-geotiff **streaming** mode.
 *
 * It opens /pyramid.tif over HTTP *Range* requests (never downloading the whole
 * 54 MB file), reads only the tiles that intersect a small window, paints them
 * to a canvas, and reports how many bytes were actually fetched.
 *
 * Open /stream.html in the Vite dev server (`bun run dev` in web/) to run it.
 * Watch the Network tab: you'll see many small `206 Partial Content` responses
 * instead of one big download.
 */

import { fromSource, type RangeFetcher } from "@hanayik/zig-geotiff";

const URL_PATH = "/pyramid.tif";

function log(msg: string) {
  const el = document.getElementById("log")!;
  el.textContent += msg + "\n";
  console.log(msg);
}

/** A Range-request fetcher that tallies the bytes it downloads. */
function countingFetcher(url: string): { fetch: RangeFetcher; total: () => number } {
  let served = 0;
  const fetch: RangeFetcher = async (offset, length) => {
    const res = await window.fetch(url, {
      headers: { Range: `bytes=${offset}-${offset + length - 1}` },
    });
    if (!res.ok && res.status !== 206) {
      throw new Error(`range fetch failed: ${res.status}`);
    }
    const buf = new Uint8Array(await res.arrayBuffer());
    served += buf.length;
    return buf;
  };
  return { fetch, total: () => served };
}

async function main() {
  // Determine the file size (HEAD request).
  const head = await fetch(URL_PATH, { method: "HEAD" });
  const fileSize = Number(head.headers.get("content-length"));
  log(`file size: ${(fileSize / 1e6).toFixed(1)} MB`);

  const { fetch: rangeFetch, total } = countingFetcher(URL_PATH);

  // Open in streaming mode: only metadata ranges are fetched here.
  const t0 = performance.now();
  const tiff = await fromSource(rangeFetch, fileSize);
  log(`metadata parsed in ${(performance.now() - t0).toFixed(0)} ms`);
  log(`bytes fetched for metadata: ${(total() / 1024).toFixed(1)} KB`);

  const count = await tiff.getImageCount();
  log(`pyramid levels: ${count}`);

  // Use the full-resolution level (index 0) and read one tile-sized window.
  const image = await tiff.getImage(0);
  const w = image.getWidth();
  const h = image.getHeight();
  const tw = image.getTileWidth();
  const th = image.getTileHeight();
  log(`level 0: ${w}x${h}, tile ${tw}x${th}, samples ${image.getSamplesPerPixel()}`);

  // Read a 2x2 block of tiles from somewhere in the middle of the image.
  const x0 = Math.min(w - 2 * tw, Math.floor(w / 2));
  const y0 = Math.min(h - 2 * th, Math.floor(h / 2));
  const win: [number, number, number, number] = [x0, y0, x0 + 2 * tw, y0 + 2 * th];

  const before = total();
  const tRead = performance.now();
  const rgb = (await image.readRasters({ window: win, interleave: true })) as Uint8Array & {
    width: number;
    height: number;
  };
  log(
    `read window ${win.join(",")} in ${(performance.now() - tRead).toFixed(0)} ms; ` +
      `tiles fetched ${((total() - before) / 1024).toFixed(1)} KB`,
  );
  log(
    `total downloaded: ${(total() / 1e6).toFixed(2)} MB of ${(fileSize / 1e6).toFixed(1)} MB ` +
      `(${((100 * total()) / fileSize).toFixed(1)}%)`,
  );

  paint(rgb, rgb.width, rgb.height, image.getSamplesPerPixel(), image.getPhotometricInterpretation());
  tiff.close();
}

/** Paint interleaved samples to the canvas (handles 1/3/4 samples per pixel,
 *  and YCbCr photometric = 6 via a JFIF conversion). */
function paint(
  data: Uint8Array,
  width: number,
  height: number,
  samples: number,
  photometric: number,
) {
  const canvas = document.getElementById("view") as HTMLCanvasElement;
  canvas.width = width;
  canvas.height = height;
  const ctx = canvas.getContext("2d")!;
  const img = ctx.createImageData(width, height);
  for (let i = 0; i < width * height; i++) {
    const s = i * samples;
    const d = i * 4;
    if (samples >= 3 && photometric === 6) {
      const Y = data[s];
      const Cb = data[s + 1] - 128;
      const Cr = data[s + 2] - 128;
      img.data[d] = Y + 1.402 * Cr;
      img.data[d + 1] = Y - 0.344136 * Cb - 0.714136 * Cr;
      img.data[d + 2] = Y + 1.772 * Cb;
      img.data[d + 3] = 255;
    } else if (samples >= 3) {
      img.data[d] = data[s];
      img.data[d + 1] = data[s + 1];
      img.data[d + 2] = data[s + 2];
      img.data[d + 3] = samples >= 4 ? data[s + 3] : 255;
    } else {
      img.data[d] = img.data[d + 1] = img.data[d + 2] = data[s];
      img.data[d + 3] = 255;
    }
  }
  ctx.putImageData(img, 0, 0);
}

main().catch((e) => log("ERROR: " + (e?.message ?? e)));
