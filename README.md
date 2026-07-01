# zig-geotiff

A pure-[Zig](https://ziglang.org) (0.16.0) port of
[geotiff.js](https://github.com/geotiffjs/geotiff.js) — a GeoTIFF/TIFF image
decoder — targeting **native (macOS ARM)** and **WebAssembly**, with an
accompanying TypeScript package whose interface mirrors geotiff.js and runs the
decoder inside Web Workers.

The entire reading pipeline is pure Zig with **no C dependencies**: TIFF /
BigTIFF parsing, IFD/tag decoding, decompression (raw, LZW, PackBits,
Deflate via our own `src/inflate.zig`, Zstandard via `std.compress.zstd`),
predictors, sub-byte normalization, float16, and RGB conversion. The same
source compiles natively and to `wasm32-freestanding`.

## Status

Conformance is defined by **matching geotiff.js**. A differential test harness
decodes the *same* GDAL-produced files (a faithful port of geotiff.js's own
`test/data/setup_data.sh`) with both the reference npm `geotiff` package and our
WASM build and compares every sample. **All in-scope fixtures match exactly**
(integers) or within float tolerance.

### Supported

- Classic TIFF and BigTIFF, little- and big-endian.
- Compression: none (1), LZW (5), JPEG (7, baseline DCT), Deflate / Adobe
  Deflate (8 / 32946), PackBits (32773), Zstandard (50000).
- Strips and tiles; planar configurations 1 (chunky) and 2 (separate).
- Sample formats: unsigned int, signed int, float (incl. float16); 1–64 bits,
  including sub-byte / n-bit normalization.
- Predictors 2 (horizontal) and 3 (floating-point).
- Windowed reads, interleaved or per-sample output, GDAL nodata fill.
- Geo helpers: origin, resolution, bounding box, tiepoints, GeoKey ids.
- RGB conversions: WhiteIsZero, BlackIsZero, Palette, CMYK, YCbCr, CIELab.

### Not yet supported

- Old-style JPEG (6), LERC (34887), WebP (50001). These are planned features (geotiff.js
  supports them). Until they land, files using these codecs are detected and
  reported as unsupported rather than mis-decoded.

## Layout

```
build.zig            # native CLI, `wasm` reactor, `test` steps
src/
  globals.zig        # field types, tag dictionary, photometric, GeoKey names
  reader.zig         # endian-aware reads over an in-memory buffer
  ifd.zig            # IFD parsing + the tag Value model
  compression.zig    # raw / LZW / PackBits / Deflate / Zstd decoders
  inflate.zig        # in-memory DEFLATE/zlib inflate (zlib inftrees/inffast port)
  jpeg.zig           # baseline JPEG decoder (byte-exact port of jpeg.js)
  predictor.zig      # horizontal & floating-point prediction reversal
  typedarray.zig     # tagged-union output buffers (JS-like coercion)
  image.zig          # GeoTIFFImage: readRasters over strips/tiles
  tiff.zig           # GeoTIFF container (header + IFD chain) + geo helpers
  rgb.zig            # colorspace -> RGB conversions
  root.zig           # library entry / public surface
  main.zig           # native CLI (std.process.Init)
  wasm.zig           # wasm32-freestanding reactor (gt_* memory API)
ts/                  # TypeScript package (see ts/README.md)
tests/
  scripts/           # pixi env + setup_data.sh (GDAL fixtures) + make_fixtures.py
  fixtures/          # generated test data (gitignored)
```

The spine is `src/tiff.zig` → `src/image.zig`. `main.zig` (native) and
`wasm.zig` (browser) are thin shells over the shared library in `root.zig`.

## Building & testing

```bash
zig build                 # native CLI -> zig-out/bin/geotiff
zig build run -- file.tif # inspect a file (metadata + per-sample raster stats)
zig build test            # Zig unit tests (inline in each module)
zig build wasm            # WebAssembly reactor -> zig-out/bin/geotiff.wasm
```

### Differential tests vs geotiff.js

```bash
# 1. Generate the GDAL fixtures once (throwaway pixi env with gdal+imagemagick):
cd tests/scripts && pixi run bash setup_data.sh

# 2. Run the conformance + worker tests (builds the WASM, compares to npm geotiff):
cd ts && bun install && bun test ./tests
```

## Performance

End-to-end `readRasters` (parse + decode), warm, macOS ARM, both decoding the
same GDAL files. Representative speedups of the WASM core vs the reference
geotiff.js:

| class                     | speedup vs geotiff.js |
|---------------------------|-----------------------|
| uncompressed / raw samples (RGB, float, int) | ~2–3× |
| LZW, PackBits             | ~2× |
| Deflate                   | ~1.1–1.5× |

We beat the reference on most paths because the WASM core does tight typed
scatter loops instead of per-sample JS reads. **Deflate** used to be our weak
spot (the reference uses [pako](https://github.com/nodeca/pako), a heavily
hand-tuned JS inflate, and `std.compress.flate` was ~1.5× slower). We now ship
our own in-memory DEFLATE (`src/inflate.zig`, a zlib `inftrees`/`inffast` port
specialized for whole-block-in-memory + known output size), which is ~1.5×
faster than pako on small strips and ~1.1× on large ones. Zstandard stays on
`std.compress.zstd`. Decoding is otherwise allocation-light (one reusable
decompression window per read).

The TypeScript package runs all of this inside Web Workers, and the decoder is
stateless per call, so a worker **pool** scales near-linearly across
tiles/images.

### Future optimizations

Ideas not yet implemented, roughly in order of expected impact. All are meant to
help **both** stripped and tiled layouts — avoid overfitting to one.

- **Decoded-block LRU cache (highest ROI, format-agnostic).** Cache the
  *decoded* (post-predictor/normalize) strip/tile keyed by block index and
  reuse it across `readRasters` calls — mirroring geotiff.js's per-image tile
  cache (`this.tiles[index]`, its `cache` option). This removes redundant
  decode whenever windows share a block: for **stripped** images a "tile" is a
  full-width strip, so every column of a square-tile grid re-inflates the same
  strips; for **tiled** images any overlapping or tile-unaligned window
  re-decodes shared native tiles. The decode unit is `getTileOrStrip` in
  `src/image.zig`, but `Image` is per-read/stateless, so the cache must live on
  the handle (`Handle` in `src/wasm.zig`, per-worker in the pool) and be
  threaded into `readRasters`. It is independent of the source bytes, so it
  composes with the streaming path and the per-read chunk reset (a cached block
  needs neither a fetch nor a re-decode). Must be **LRU-bounded by bytes**
  (decoded RGB is larger than the compressed input) with a knob to size/disable
  it.
- **WASM SIMD for the compute-bound codecs.** Enable `simd128` (+`bulk_memory`)
  on the wasm target in `build.zig` and vectorize the hot loops with `@Vector`:
  the baseline-JPEG IDCT/colour in `src/jpeg.zig` (the dominant cost for tiled
  whole-slide JPEG imagery) and the horizontal differencing in
  `src/predictor.zig`. Little benefit for pure DEFLATE (inflate is inherently
  serial), large benefit for JPEG slides.
- **Batch multiple windows per worker message.** A tiled viewer issues one
  `readRasters` (and one `postMessage`) per tile; batching several windows into
  one worker request amortizes the message + WASM-boundary + output-allocation
  overhead when many small tiles are read. Touches `ts/src/worker.ts` and
  `ts/src/workerClient.ts`.
- **Tune the shared block cache** (`ts/src/workerClient.ts` `BlockCache` in
  `fromUrl`): block size vs. request count vs. over-fetch, and the LRU byte
  budget — matters most for remote/high-latency sources.

## License

MIT (matching geotiff.js).
