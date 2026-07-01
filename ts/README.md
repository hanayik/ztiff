# @hanayik/zig-geotiff

TypeScript bindings for [zig-geotiff](../README.md) — a pure-Zig WebAssembly
port of [geotiff.js](https://github.com/geotiffjs/geotiff.js). The decoder runs
in WASM (optionally inside Web Workers) and the API mirrors geotiff.js so it is
close to a drop-in replacement for reading.

## Install / build

The compiled `geotiff.wasm` is **embedded** in the JS bundle (base64), so the
package is self-contained — consumers never fetch or supply a separate binary.

```bash
bun install
bun run build        # builds the Zig WASM, embeds it, compiles TS -> dist/
bun test ./tests     # differential tests vs the reference `geotiff` package
```

The build runs `scripts/embed-wasm.mjs` (via the `generate:wasm` /
`prebuild` / `pretest` hooks) which reads `zig-out/bin/geotiff.wasm` and writes
`src/wasm-inline.ts` (git-ignored). Works in browsers, Bun and Node with no
runtime-specific fetch/file logic.

## Three layers of API

1. **`WasmRunner`** — thin, synchronous binding to the WASM exports.
2. **`ZigGeoTIFF` / `fromArrayBuffer`** — geotiff.js-style facade (main thread).
3. **`GeoTIFFWorkerPool`** — runs decoding across a pool of Web Workers.

### 1. geotiff.js-style API (main thread)

```ts
import { fromArrayBuffer } from "@hanayik/zig-geotiff";

// No WASM source needed — the module is embedded in the bundle.
const resp = await fetch("example.tif");
const tiff = await fromArrayBuffer(await resp.arrayBuffer());

const image = await tiff.getImage();          // first sub-file (IFD 0)
console.log(image.getWidth(), image.getHeight(), image.getSamplesPerPixel());
console.log(image.getBoundingBox());           // [minX, minY, maxX, maxY]
console.log(image.getResolution());            // [x, y, z]

// Per-sample arrays (one TypedArray per band) + width/height:
const rasters = await image.readRasters();
console.log(rasters.length, rasters.width, rasters.height);
console.log(rasters[0][0]);                    // first pixel, first band

// Interleaved (single array, pixel-major):
const interleaved = await image.readRasters({ interleave: true });

// Windowed read [x0, y0, x1, y1] in pixels:
const sub = await image.readRasters({ window: [0, 0, 256, 256] });

tiff.close();                                  // release WASM memory
```

`readRasters` returns typed arrays sized to each sample's format/bit-depth
(`Uint8Array`, `Int16Array`, `Float32Array`, …), exactly like geotiff.js.

To reuse a single instance (or supply your own WASM bytes / a precompiled
`WebAssembly.Module`), create a `WasmRunner` and pass it as the optional second
argument:

```ts
import { WasmRunner, fromArrayBuffer } from "@hanayik/zig-geotiff";

const runner = await WasmRunner.init();          // embedded WASM (default)
// const runner = await WasmRunner.init(myBytes); // or your own bytes/module
const tiff = await fromArrayBuffer(buffer, runner);
```

### 2. Web Worker pool (off the main thread)

Decoding heavy/compressed imagery off the UI thread, parallelized across cores:

```ts
import { GeoTIFFWorkerPool } from "@hanayik/zig-geotiff";

// Each worker uses its own embedded WASM instance. Defaults to
// navigator.hardwareConcurrency. Pass bytes as the first arg to override.
const pool = await GeoTIFFWorkerPool.create(undefined, { size: 4 });

const bytes = await (await fetch("example.tif")).arrayBuffer();
const tiff = await pool.fromArrayBuffer(bytes);  // opened on every worker
const image = await tiff.getImage(0);            // image.meta has dims/bbox/...

// Decodes are routed to the least-busy worker, so these run in parallel:
const [full, tileA, tileB] = await Promise.all([
  image.readRasters(),
  image.readRasters({ window: [0, 0, 512, 512] }),
  image.readRasters({ window: [512, 0, 1024, 512] }),
]);
// Raster buffers are transferred back (zero-copy) from the worker.

await tiff.close();
pool.destroy();
```

Bundlers that need an explicit worker entry can pass a `workerFactory`:

```ts
const pool = await GeoTIFFWorkerPool.create(undefined, {
  size: 4,
  workerFactory: () => new Worker(new URL("./worker.js", import.meta.url), { type: "module" }),
});
```

### 3. Low-level runner

`WasmRunner` exposes the raw handle-based API (`open`, `width`, `readRasters`,
`boundingBox`, `close`, …) if you want full control over memory and decoding;
see `src/runner.ts`.

## Compatibility notes vs geotiff.js

- Reading only (no writing). `readRGB` colorspace conversions are available in
  the Zig core; the TS facade currently exposes `readRasters` + metadata.
- JPEG (baseline) is supported; LERC and WebP compression are not yet (planned).
- `fromArrayBuffer` uses the embedded WASM by default; pass a `WasmRunner` as the
  optional second argument to reuse an instance or supply your own bytes.

## Files

```
src/runner.ts        # WASM binding (WasmRunner)
src/wasm-inline.ts   # generated: embedded geotiff.wasm as base64 (git-ignored)
src/core.ts          # geotiff.js-style facade (ZigGeoTIFF / fromArrayBuffer)
src/worker.ts        # Web Worker entry (runs the WASM decoder)
src/workerClient.ts  # main-thread pool/client (GeoTIFFWorkerPool)
src/index.ts         # package entry / re-exports
scripts/embed-wasm.mjs # embeds zig-out/bin/geotiff.wasm -> src/wasm-inline.ts
tests/compare.test.ts# differential conformance vs npm `geotiff`
tests/worker.test.ts # worker-pool smoke test
```
