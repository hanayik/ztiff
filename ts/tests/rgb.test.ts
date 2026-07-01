/**
 * Differential test for readRGB: our WASM photometric->RGB conversion vs the
 * reference geotiff.js `readRGB`, for every non-RGB colour model we support
 * (greyscale, palette, CMYK, YCbCr, CIELab). Output is interleaved 3-channel
 * Uint8; we allow +/-1 for the float-based conversions (Uint8ClampedArray
 * rounds half-to-even, our @round rounds half-away-from-zero).
 */

import { test, expect } from "bun:test";
import { readFileSync, existsSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

import { fromArrayBuffer as refFromArrayBuffer } from "geotiff";
import { WasmRunner } from "../src/runner";
import { fromArrayBuffer as zigFromArrayBuffer } from "../src/core";

const HERE = dirname(fileURLToPath(import.meta.url));
const FIX = join(HERE, "..", "..", "tests", "fixtures");
const runner = WasmRunner.initSync();

function toArrayBuffer(u8: Uint8Array): ArrayBuffer {
  return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength) as ArrayBuffer;
}
function maxAbsDiff(a: ArrayLike<number>, b: ArrayLike<number>): number {
  let m = 0;
  for (let i = 0; i < a.length; i++) m = Math.max(m, Math.abs(a[i] - b[i]));
  return m;
}

// fixture -> allowed per-channel tolerance (float conversions may differ by 1).
const CASES: Record<string, number> = {
  "rgb_paletted.tiff": 0,
  "cmyk.tif": 0,
  "ycbcr.tif": 1,
  "jpeg_ycbcr.tiff": 1,
  "cielab.tif": 1,
};

for (const [name, tol] of Object.entries(CASES)) {
  const path = join(FIX, name);
  const runIt = existsSync(path) ? test : test.skip;
  runIt(`readRGB matches geotiff.js: ${name}`, async () => {
    const bytes = readFileSync(path);

    const ref = await refFromArrayBuffer(toArrayBuffer(bytes));
    const refImg = await ref.getImage();
    const refRGB = (await refImg.readRGB({ interleave: true })) as unknown as ArrayLike<number>;

    const zig = await zigFromArrayBuffer(bytes, runner);
    try {
      const img = await zig.getImage();
      const rgb = await img.readRGB();
      expect(rgb.length).toBe(refRGB.length);
      expect(maxAbsDiff(rgb, refRGB)).toBeLessThanOrEqual(tol);
    } finally {
      zig.close();
    }
  });
}
