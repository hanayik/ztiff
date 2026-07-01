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
const WASM = join(HERE, "..", "src", "geotiff.wasm");

const wasmBytes = readFileSync(WASM);
const runner = WasmRunner.initSync(wasmBytes);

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
  pool = await GeoTIFFWorkerPool.create(wasmBytes, { size: 3, workerFactory });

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
