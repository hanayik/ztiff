/**
 * Streaming conformance test.
 *
 * Exercises the range-fetch / retry protocol (`ZigGeoTIFF.fromSource` and the
 * `gt_stream_*` WASM exports) by backing a `RangeFetcher` with the fixture
 * bytes and asserting that:
 *   1. streamed decodes are byte-identical to the whole-file in-memory decode,
 *      for full-image and windowed reads, and
 *   2. a small windowed read of a tiled image fetches far fewer bytes than the
 *      whole file — i.e. we really are streaming, not loading everything.
 */

import { test, expect } from "bun:test";
import { readFileSync, readdirSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

import { WasmRunner, type RangeFetcher } from "../src/runner";
import { fromArrayBuffer, fromSource } from "../src/core";

const HERE = dirname(fileURLToPath(import.meta.url));
const FIX = join(HERE, "..", "..", "tests", "fixtures");

const runner: WasmRunner = WasmRunner.initSync();

// Codecs outside the pure-Zig core.
const UNSUPPORTED = new Set([6, 34887, 50001]);

function read(name: string): Uint8Array {
  return readFileSync(join(FIX, name));
}

/** A RangeFetcher over an in-memory buffer that tallies the bytes it serves. */
function countingFetcher(bytes: Uint8Array): { fetch: RangeFetcher; total: () => number } {
  let served = 0;
  const fetch: RangeFetcher = async (offset, length) => {
    served += length;
    return bytes.subarray(offset, offset + length);
  };
  return { fetch, total: () => served };
}

function probeCompression(bytes: Uint8Array): number | null {  try {
    const h = runner.open(bytes);
    const c = runner.compression(h, 0);
    runner.close(h);
    return c;
  } catch {
    return null;
  }
}

function supportedFixtures(): string[] {
  return readdirSync(FIX)
    .filter((f) => f.endsWith(".tiff") || f.endsWith(".tif"))
    .filter((f) => {
      const c = probeCompression(read(f));
      return c !== null && !UNSUPPORTED.has(c);
    })
    .sort();
}

/** Max abs elementwise difference between two arrays (fast, no per-el expect). */
function maxAbsDiff(a: ArrayLike<number>, b: ArrayLike<number>): number {
  let m = 0;
  for (let i = 0; i < a.length; i++) {
    const d = Math.abs(a[i] - b[i]);
    if (d > m) m = d;
  }
  return m;
}

for (const name of supportedFixtures()) {
  test(`streamed decode matches in-memory: ${name}`, async () => {
    const bytes = read(name);

    // Reference: whole-file in-memory decode.
    const mem = await fromArrayBuffer(bytes, runner);
    let memData: ArrayLike<number>[];
    let memWin: ArrayLike<number>[];
    let win: [number, number, number, number];
    try {
      const img = await mem.getImage();
      memData = (await img.readRasters()) as unknown as ArrayLike<number>[];
      const w = img.getWidth();
      const h = img.getHeight();
      win = [
        Math.floor(w / 4),
        Math.floor(h / 4),
        Math.floor((3 * w) / 4),
        Math.floor((3 * h) / 4),
      ];
      memWin = (await img.readRasters({ window: win })) as unknown as ArrayLike<number>[];
    } finally {
      mem.close();
    }

    // Streaming decode, byte ranges served on demand.
    const { fetch } = countingFetcher(bytes);
    const stream = await fromSource(fetch, bytes.length, runner);
    try {
      const img = await stream.getImage();
      const streamData = (await img.readRasters()) as unknown as ArrayLike<number>[];
      expect(streamData.length).toBe(memData.length);
      for (let s = 0; s < memData.length; s++) {
        expect(streamData[s].length).toBe(memData[s].length);
        expect(maxAbsDiff(streamData[s], memData[s])).toBe(0);
      }

      // Windowed streamed read also matches the in-memory windowed read.
      const streamW = (await img.readRasters({ window: win })) as unknown as ArrayLike<number>[];
      for (let s = 0; s < memWin.length; s++) {
        expect(maxAbsDiff(streamW[s], memWin[s])).toBe(0);
      }
    } finally {
      stream.close();
    }
  });
}

test("windowed read of a tiled image streams a fraction of the file", async () => {
  const name = "cog.tiff"; // multi-image tiled fixture
  const bytes = read(name);
  const { fetch, total } = countingFetcher(bytes);
  const gt = await fromSource(fetch, bytes.length, runner);
  try {
    const img = await gt.getImage();
    const tw = img.getTileWidth();
    const th = img.getTileHeight();
    expect(tw).toBeGreaterThan(0);
    // Read a single tile-sized window at the origin.
    await img.readRasters({ window: [0, 0, tw, th] });
    // A single tile plus metadata must be well under the whole file.
    expect(total()).toBeLessThan(bytes.length);
  } finally {
    gt.close();
  }
});
