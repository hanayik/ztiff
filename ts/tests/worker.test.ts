/**
 * Smoke test for the web-worker pool: decode several fixtures across a pool of
 * workers and verify the result matches the in-thread WASM decoder exactly.
 *
 * The pool uses `src/worker.ts` directly (Bun loads TS workers). Parallel
 * decodes are dispatched and awaited together to exercise least-busy routing.
 */

import { test, expect, afterAll } from "bun:test";
import { readFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

import { WasmRunner } from "../src/runner";
import { GeoTIFFWorkerPool } from "../src/workerClient";

const HERE = dirname(fileURLToPath(import.meta.url));
const FIX = join(HERE, "..", "..", "tests", "fixtures");

// Embedded WASM in both the in-thread runner and the worker pool.
const runner = WasmRunner.initSync();

// Reference (in-thread) decode for cross-checking the worker output.
function inThread(name: string) {
  const h = runner.open(readFileSync(join(FIX, name)));
  const res = runner.readRasters(h, 0, {});
  runner.close(h);
  return res;
}

const workerFactory = () =>
  new Worker(new URL("../src/worker.ts", import.meta.url), { type: "module" });

let pool: GeoTIFFWorkerPool;

afterAll(() => {
  pool?.destroy();
});

test("worker pool decodes match the in-thread decoder", async () => {
  pool = await GeoTIFFWorkerPool.create(undefined, { size: 3, workerFactory });

  const files = ["stripped.tiff", "lzw.tiff", "deflate.tiff", "rgb.tiff", "zstd.tiff"];

  // Open + decode all files in parallel across the pool.
  const results = await Promise.all(
    files.map(async (name) => {
      const gt = await pool.fromArrayBuffer(readFileSync(join(FIX, name)));
      const img = await gt.getImage(0);
      const raster = await img.readRasters();
      await gt.close();
      return { name, img, raster };
    }),
  );

  for (const { name, img, raster } of results) {
    const expected = inThread(name);
    expect(img.getWidth()).toBe(expected.width);
    expect(img.getHeight()).toBe(expected.height);
    expect(raster.data.length).toBe(expected.data.length);
    for (let s = 0; s < expected.data.length; s++) {
      expect(raster.data[s].length).toBe(expected.data[s].length);
      // Spot-check a handful of values for an exact match.
      const n = expected.data[s].length;
      for (const i of [0, (n / 2) | 0, n - 1]) {
        expect(raster.data[s][i]).toBe(expected.data[s][i]);
      }
    }
  }
});

test("worker pool STREAMING (HTTP Range) matches the in-thread decoder", async () => {
  // A tiny static server that honours Range requests over the fixtures.
  const server = Bun.serve({
    port: 0,
    fetch(req) {
      const name = decodeURIComponent(new URL(req.url).pathname.slice(1));
      const buf = readFileSync(join(FIX, name));
      const total = buf.byteLength;
      if (req.method === "HEAD") {
        return new Response(null, {
          headers: { "content-length": String(total), "accept-ranges": "bytes" },
        });
      }
      const range = req.headers.get("range");
      if (range) {
        const m = /bytes=(\d+)-(\d+)/.exec(range)!;
        const start = Number(m[1]);
        const end = Math.min(Number(m[2]), total - 1);
        const slice = buf.subarray(start, end + 1);
        return new Response(slice, {
          status: 206,
          headers: {
            "content-range": `bytes ${start}-${end}/${total}`,
            "content-length": String(slice.byteLength),
          },
        });
      }
      return new Response(buf, { headers: { "content-length": String(total) } });
    },
  });

  const streamPool = await GeoTIFFWorkerPool.create(undefined, { size: 3, workerFactory });
  try {
    const files = ["stripped.tiff", "lzw.tiff", "deflate.tiff", "rgb.tiff", "tiled.tiff"];
    const results = await Promise.all(
      files.map(async (name) => {
        const gt = await streamPool.fromUrl(`http://localhost:${server.port}/${name}`);
        const img = await gt.getImage(0);
        const raster = await img.readRasters();
        await gt.close();
        return { name, img, raster };
      }),
    );
    for (const { name, img, raster } of results) {
      const expected = inThread(name);
      expect(img.getWidth()).toBe(expected.width);
      expect(img.getHeight()).toBe(expected.height);
      expect(raster.data.length).toBe(expected.data.length);
      for (let s = 0; s < expected.data.length; s++) {
        const n = expected.data[s].length;
        for (const i of [0, (n / 2) | 0, n - 1]) {
          expect(raster.data[s][i]).toBe(expected.data[s][i]);
        }
      }
    }
  } finally {
    streamPool.destroy();
    server.stop(true);
  }
});
