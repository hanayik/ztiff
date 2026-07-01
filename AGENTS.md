# AGENTS.md

Guidance for AI agents working on **zig-geotiff**, a pure-Zig (0.16.0) port of
[geotiffjs/geotiff.js](https://github.com/geotiffjs/geotiff.js) (a GeoTIFF/TIFF
decoder) targeting native macOS ARM and WebAssembly.

## Quick onboarding (read this first)

- **What it is:** a TIFF/GeoTIFF *reader*. Bytes in → parse header + IFD chain →
  pick an image (IFD) → `readRasters` decodes strips/tiles into typed arrays.
- **Where to start reading:** `src/tiff.zig` (the `GeoTIFF` container + header
  parsing) flows into `src/image.zig` (`Image.readRasters`, the spine of
  decoding). Follow it into `src/ifd.zig` (tags), `src/compression.zig`
  (codecs), `src/predictor.zig` and `src/typedarray.zig`. `src/main.zig`
  (native) and `src/wasm.zig` (browser) are thin shells over `src/root.zig`.
- **The one rule:** correctness == matching geotiff.js. The reference is the npm
  `geotiff` package (installed in `ts/node_modules`), run against the *same*
  GDAL files by the differential harness `ts/tests/compare.test.ts`. After any
  change run the Zig unit tests **and** that harness.
- **Bytes come from a `Source`, not necessarily a whole-file buffer.** The whole
  file *may* be resident (`MemorySource`, the default via `fromBytes`), but the
  reader is written against `src/source.zig`'s `Source` abstraction so metadata
  and tiles are fetched on demand. This mirrors geotiff.js's `source.fetch`.
  Native code can stream from disk (`FileSource`, positioned reads); the browser
  streams via the WASM `gt_stream_*` retry protocol (see *Streaming* below).
- **Common gotchas** are under *Pitfalls* at the bottom — skim them before
  debugging "wrong output" or a hang (it is usually voxel/sample order,
  endianness, a `@intCast` overflow, or an arena-vs-freeing-allocator leak).

## Core principles

- **Pure Zig, no C.** TIFF/BigTIFF parsing, all decompression (raw, LZW,
  PackBits, Deflate via `std.compress.flate`, Zstd via `std.compress.zstd`),
  predictors, normalization and RGB all live in Zig so one source compiles
  natively and to `wasm32-freestanding`. Do **not** add C deps. JPEG, LERC and
  WebP. JPEG (baseline DCT) **is** supported: a faithful byte-exact port of
  geotiff.js's `jpeg.js` lives in `src/jpeg.zig`. LERC and WebP are still
  important features we need to support (geotiff.js supports them); implement
  them in pure Zig too.
- **Functional style.** Decoders are pure `bytes -> owned bytes` functions.
  Geo/RGB helpers are pure. The mutable surface is confined to the FFI shells
  (`wasm.zig` session/handle state) and in-place predictor reversal.
- **Match JS semantics where they leak.** Sample values are carried as `f64`
  (lossless for ≤32-bit ints and all supported floats), and writes into output
  `TypedArray`s use JS-`TypedArray` coercion (truncate-toward-zero then wrap) —
  see `typedarray.zig`'s `jsToInt`. Several geotiff.js quirks are reproduced on
  purpose (e.g. `normalizeArray` reads multi-byte values **big-endian** via
  `DataView` defaults; the LZW dictionary char table masks like a `Uint8Array`).

## Architecture

- `src/source.zig` — the `Source` byte-range abstraction (geotiff.js's
  `BaseSource`). `read`/`peek`/`size`; `MemorySource` (whole buffer resident,
  zero-copy peeks) and `SliceStore` (a set of fetched ranges that records the
  missing range on a miss, for the streaming retry protocol). `FileSource`
  (`src/filesource.zig`, native only) does synchronous positioned reads.
- `src/tiff.zig` — `GeoTIFF.fromSource` (and the `fromBytes` memory-source
  wrapper): BOM/magic, classic vs BigTIFF, walks the IFD chain, fetching each
  directory (and external tag values) on demand. Owns an arena backing all
  decoded tag values. Also the geo helpers
  (`getOrigin`/`getResolution`/`getBoundingBox`/`getTiePoints`).
- `src/image.zig` — `Image.readRasters` / `readInto` / `getTileOrStrip`. The
  decode flow per block: fetch slice **through the `Source`** → `compression.decode`
  → reverse predictor → `normalizeArray` (sub-byte) → scatter samples into output
  `TypedArray`s. `tileByteRange`/`blockIndex` expose a block's file range so a
  streaming host can prefetch exactly what a window needs. Handles strips/tiles,
  planar config 1 & 2, windows, interleave. For planar 1 a tile is decoded
  **once** and reused across samples (don't regress this).
- `src/ifd.zig` — `parseIfdAt(arena, source, le, big_tiff, offset)` (source-driven,
  a port of `parseFileDirectoryAt`) + the `Value` tagged union (typed slices)
  with `floatAt`/`intAt` coercion accessors.
- `src/compression.zig` — codecs. `decode(alloc, compression, input, scratch,
  expected)`: `scratch` is a reusable window (sized by `scratchSize`, allocated
  once per read), `expected` preallocates the output. LZW is a faithful port of
  `lzw.js` (MSB-first, early code-width change). Deflate delegates to
  `src/inflate.zig`.
- `src/inflate.zig` — our own DEFLATE/zlib inflate (zlib `inftrees`/`inffast`
  port) specialized for whole-block-in-memory + known output size; faster than
  pako. `src/jpeg.zig` — baseline JPEG decoder, a byte-exact port of
  geotiff.js's `jpeg.js` (no colour transform; used from `image.zig`).
- `src/predictor.zig` — predictor 2 (8/16/32-bit) and 3 (float), in place.
- `src/typedarray.zig` — `TypedArray` union + `alloc`/`set`/`get`/`bytes`.
- `src/reader.zig` — endian-aware reads over a fetched slice; carries a `base`
  (absolute file offset of `bytes[0]`) and `covers`, mirroring geotiff.js's
  `DataSlice`.
- `src/globals.zig` — field types, the tag dictionary, photometric, GeoKey names.
- `src/main.zig` — native CLI via `std.process.Init`; reads a file, prints
  metadata + per-sample raster min/max/sum (a quick diff fingerprint).
- `src/wasm.zig` — `wasm32-freestanding` reactor. `gt_*` memory-staging API:
  `gt_alloc`/`gt_open`/metadata getters/`gt_read_rasters`/`gt_result_*`. Outputs
  are exposed zero-copy (ptr + dtype + len). Uses the **freeing** wasm allocator
  for the read path (see Pitfalls) and frees result arrays in `clearResult`.
  Streaming: `gt_stream_open`/`gt_stream_add_chunk`/`gt_stream_parse`/
  `gt_stream_needed_offset|len` + `gt_tile_range` drive the JS-orchestrated
  range-fetch retry loop (`error.OutOfBounds` → `NEED_MORE`).

## Streaming (don't assume the whole file is resident)

The reader fetches metadata and tile bytes through a `Source`. Two front-ends:

- **Native (`FileSource`):** truly synchronous positioned reads (via
  `std.Io.File.readPositionalAll`). `geotiff --stream <file>` exercises it; it
  streams only the ranges a read touches.
- **Browser (WASM):** JS `fetch` is async but WASM calls are sync, so the core
  can't fetch itself. Any operation needing an absent range returns
  `error.OutOfBounds`; `SliceStore` records the exact missing range; the WASM
  layer surfaces it (`gt_stream_parse` → 1, `gt_read_rasters` → `NEED_MORE`).
  The JS runner fetches that range, stages it with `gt_stream_add_chunk`, and
  retries. For reads, the TS `readRastersStream` first **prefetches** every
  tile/strip overlapping the window (via `gt_tile_range`) so the decode is a
  single pass — otherwise each missing tile would restart the read (O(tiles²)).

When adding a decode path, keep it `Source`-agnostic: fetch block bytes via
`self.source.fetch(...)` (zero-copy `peek` for memory, a copy for streaming),
never index a whole-file buffer.
- `ts/` — the TypeScript package: `runner.ts` (WASM binding), `core.ts`
  (geotiff.js-style facade), `worker.ts` + `workerClient.ts` (Web Worker pool).
  The compiled `geotiff.wasm` is **embedded** as base64 in `wasm-inline.ts`
  (generated by `scripts/embed-wasm.mjs`, git-ignored) so the package is
  self-contained; `WasmRunner.init()` and `GeoTIFFWorkerPool.create()` default
  to the embedded bytes and callers need not fetch/supply a binary. Regenerate
  after `zig build wasm` via `bun run generate:wasm` (the `build`/`pretest`
  hooks do this automatically).

## Building & testing

```bash
zig build              # native CLI
zig build test         # Zig unit tests (inline in every module)
zig build wasm         # WebAssembly reactor
cd ts && bun test ./tests   # differential vs npm geotiff + worker smoke test
```

### Test data & harness

- Fixtures are **byte-identical to geotiff.js's own** test data: a faithful port
  of its `test/data/setup_data.sh` lives at `tests/scripts/setup_data.sh` and is
  run inside a throwaway pixi env that provides GDAL + ImageMagick:
  `cd tests/scripts && pixi run bash setup_data.sh`. Output → `tests/fixtures/`
  (gitignored; regenerate as needed). `make_fixtures.py` is a tifffile-based
  fallback if GDAL is unavailable.
- `ts/tests/compare.test.ts` decodes each fixture with both the reference npm
  `geotiff` and our WASM build and compares every sample (exact for ints,
  ≤1e-3 for floats), in separate/interleaved/windowed modes. **Add or adjust a
  case here whenever you add or change a decode path.** Files using codecs we
  don't yet support are auto-skipped via a compression probe; Zstd
  (which the npm build can't decode) is checked against an uncompressed twin.

### Adding support for a feature

1. Implement the pure function (codec/transform) in the right `src/*` module
   **with an inline unit test**.
2. Wire it into the decode flow in `image.zig` (or the codec dispatch in
   `compression.zig`).
3. Expose anything new across the WASM boundary in `wasm.zig` and the TS
   `runner.ts` if the JS API needs it.
4. Generate/locate a fixture (extend `setup_data.sh`) and add a comparison case.
5. Run `zig build test` **and** `cd ts && bun test ./tests`; expect zero diffs.

## Pitfalls

- **`@intCast` overflow = silent hang in ReleaseFast.** In Debug it panics
  ("integer does not fit"); in ReleaseFast (the WASM build) it is UB and can
  corrupt locals into an infinite loop. This bit the LZW dictionary init (codes
  256/257 don't fit `u8` — geotiff.js relies on `Uint8Array` masking; use
  `@truncate`). When something hangs only in WASM, suspect a cast.
- **Arena vs freeing allocator.** Per-block decode scratch (esp. Zstd's multi-MB
  window) must come from a **freeing** allocator or it leaks per strip → OOM in
  wasm32. `wasm.zig` deliberately passes `std.heap.wasm_allocator` (not the
  metadata arena) to `readRasters` and frees outputs in `clearResult`.
- **WASM pointers are unsigned.** In JS, treat exported pointers as `ptr >>> 0`
  before constructing views, or addresses >2³¹ read as negative (`RangeError`).
- **Always `close()` handles in the harness** (the test helper does this in
  `finally`); leaked handles grow WASM memory across the suite and cause later
  cascades.
- **geotiff.js quirks are load-bearing.** `normalizeArray` uses big-endian
  `DataView` reads regardless of file endianness; `readRasters` value coercion
  matches JS `TypedArray` assignment. Don't "fix" these to match intuition —
  match the reference (the harness decides).
- **tifffile vs GDAL fixtures.** tifffile needs explicit `planarconfig` or it
  treats a trailing sample axis as pages. Prefer the GDAL `setup_data.sh` data;
  it is what geotiff.js itself tests against.
- **Performance:** decode is allocation-light (one reusable window per read).
  Deflate uses our own in-memory inflate (`src/inflate.zig`, a zlib
  `inftrees`/`inffast` port specialized for whole-block-in-memory + known
  output size); it is ~1.5× faster than pako on small strips and ~1.1× on large
  ones (std `compress.flate` was ~1.5× *slower* than pako). Zstd stays on std.
  Don't reintroduce per-strip window allocs.
