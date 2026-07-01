/**
 * Tile-grid benchmark harness. Given an engine + pyramid level, it decodes the
 * whole level as a grid of `tileSize` windows (mimicking a tiled histopathology
 * viewer fetching many tiles) and paints each tile to the canvas *as it
 * decodes*, so you can watch the fill in real time.
 *
 * Timing stays fair: `decodeMs` is decode wall-time only.
 *   - Main thread (concurrency 1): the sum of each tile's decode duration,
 *     which excludes the rAF yields we insert purely so the browser can paint.
 *   - Worker pool: wall-clock from start to the last tile's decode resolving
 *     (painting runs concurrently via rAF and never blocks the workers).
 */

import type { Engine, LevelInfo, Rect, TileResult } from "./engines";

export interface BenchResult {
  engine: string;
  mode: string;
  level: number;
  tileSize: number;
  tiles: number;
  concurrency: number;
  totalMs: number;
  decodeMs: number; // decode wall-time (paint excluded)
  drawMs: number; // canvas blit time
  tilesPerSec: number; // based on decode wall-time
  megapixels: number;
  mpixPerSec: number; // based on decode wall-time
}

export interface BenchOptions {
  level: number;
  tileSize: number;
  mode: string;
  concurrency: number;
  onProgress?: (done: number, total: number) => void;
}

/** Paint at most one animation frame's worth of work between decode yields. */
const FRAME_MS = 16;

function tileGrid(level: LevelInfo, tileSize: number): Rect[] {
  const rects: Rect[] = [];
  for (let y = 0; y < level.height; y += tileSize) {
    for (let x = 0; x < level.width; x += tileSize) {
      const x1 = Math.min(x + tileSize, level.width);
      const y1 = Math.min(y + tileSize, level.height);
      rects.push([x, y, x1, y1]);
    }
  }
  return rects;
}

/** Convert an interleaved tile to RGBA and blit onto the level-sized canvas.
 *  `photometric` selects the colour model: 6 = YCbCr (JPEG whole-slide images)
 *  is converted to RGB via the JFIF formula; everything else is treated as
 *  RGB(A)/greyscale as before. */
function drawTile(
  ctx: CanvasRenderingContext2D,
  tile: TileResult,
  x0: number,
  y0: number,
  photometric: number,
): void {
  const { data, width, height, samples } = tile;
  const rgba = new Uint8ClampedArray(width * height * 4);
  if (samples >= 3 && photometric === 6) {
    // YCbCr -> RGB (BT.601 / JFIF).
    for (let i = 0, p = 0; i < width * height; i++, p += 4) {
      const s = i * samples;
      const Y = data[s];
      const Cb = data[s + 1] - 128;
      const Cr = data[s + 2] - 128;
      rgba[p] = Y + 1.402 * Cr;
      rgba[p + 1] = Y - 0.344136 * Cb - 0.714136 * Cr;
      rgba[p + 2] = Y + 1.772 * Cb;
      rgba[p + 3] = 255;
    }
  } else if (samples >= 3) {
    for (let i = 0, p = 0; i < width * height; i++, p += 4) {
      const s = i * samples;
      rgba[p] = data[s];
      rgba[p + 1] = data[s + 1];
      rgba[p + 2] = data[s + 2];
      rgba[p + 3] = samples >= 4 ? data[s + 3] : 255;
    }
  } else {
    for (let i = 0, p = 0; i < width * height; i++, p += 4) {
      const v = data[i * samples];
      rgba[p] = rgba[p + 1] = rgba[p + 2] = v;
      rgba[p + 3] = 255;
    }
  }
  ctx.putImageData(new ImageData(rgba, width, height), x0, y0);
}

const raf = (): Promise<void> =>
  new Promise((res) => requestAnimationFrame(() => res()));

interface Queued {
  rect: Rect;
  tile: TileResult;
}

export async function runBenchmark(
  engine: Engine,
  level: LevelInfo,
  canvas: HTMLCanvasElement,
  opts: BenchOptions,
): Promise<BenchResult> {
  const rects = tileGrid(level, opts.tileSize);
  canvas.width = level.width;
  canvas.height = level.height;
  const ctx = canvas.getContext("2d", { willReadFrequently: false })!;
  ctx.clearRect(0, 0, canvas.width, canvas.height);

  const concurrency = Math.max(1, opts.concurrency);

  // Tiles waiting to be painted, drained by the rAF pump below.
  const queue: Queued[] = [];
  let drawMs = 0;
  let decodeBusy = 0; // summed per-tile decode durations
  let lastDecodeEnd = performance.now();
  let done = 0;
  let next = 0;
  let decoding = true;

  // Paint pump: drain the queue each animation frame so the canvas fills live.
  function pump(): void {
    if (queue.length) {
      const d0 = performance.now();
      for (const q of queue.splice(0)) drawTile(ctx, q.tile, q.rect[0], q.rect[1], level.photometric);
      drawMs += performance.now() - d0;
    }
    if (decoding || queue.length) requestAnimationFrame(pump);
  }

  const start = performance.now();
  requestAnimationFrame(pump);

  let lastYield = start;
  async function worker(): Promise<void> {
    for (;;) {
      const i = next++;
      if (i >= rects.length) break;
      const t0 = performance.now();
      const tile = await engine.readTile(level.index, rects[i]);
      const t1 = performance.now();
      decodeBusy += t1 - t0;
      lastDecodeEnd = t1;
      queue.push({ rect: rects[i], tile });
      done++;
      if (opts.onProgress && (done % 4 === 0 || done === rects.length)) {
        opts.onProgress(done, rects.length);
      }
      // On the main thread nothing yields on its own, so the canvas never
      // paints mid-run. Yield to a frame once ~16ms of decoding has elapsed:
      // a fast engine paints many tiles per frame, a slow one fewer, so the
      // visible fill speed still reflects real throughput. The wait itself is
      // excluded from `decodeBusy` (we only time readTile).
      if (concurrency === 1 && t1 - lastYield >= FRAME_MS) {
        await raf();
        lastYield = performance.now();
      }
    }
  }

  await Promise.all(Array.from({ length: concurrency }, () => worker()));

  // Decode wall-time: summed durations on the main thread (paint yields
  // excluded), true wall-clock across the pool otherwise.
  const decodeMs = concurrency === 1 ? decodeBusy : lastDecodeEnd - start;

  // Let the pump finish draining any queued tiles.
  decoding = false;
  while (queue.length) await raf();

  const totalMs = performance.now() - start;
  const megapixels = (level.width * level.height) / 1e6;
  return {
    engine: engine.name,
    mode: opts.mode,
    level: level.index,
    tileSize: opts.tileSize,
    tiles: rects.length,
    concurrency,
    totalMs,
    decodeMs,
    drawMs,
    tilesPerSec: rects.length / (decodeMs / 1000),
    megapixels,
    mpixPerSec: megapixels / (decodeMs / 1000),
  };
}
