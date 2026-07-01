# zig-geotiff

A pure-[Zig](https://ziglang.org) (0.16.0) port of
[geotiff.js](https://github.com/geotiffjs/geotiff.js) — a GeoTIFF/TIFF image
decoder — targeting **native (macOS ARM)** and **WebAssembly**, with an
accompanying TypeScript package whose interface mirrors geotiff.js and runs the
decoder inside Web Workers.

The entire reading pipeline is pure Zig with **no C dependencies**: TIFF /
BigTIFF parsing, IFD/tag decoding, decompression (raw, LZW, PackBits,
Deflate via `std.compress.flate`, Zstandard via `std.compress.zstd`),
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
- Compression: none (1), LZW (5), Deflate / Adobe Deflate (8 / 32946),
  PackBits (32773), Zstandard (50000).
- Strips and tiles; planar configurations 1 (chunky) and 2 (separate).
- Sample formats: unsigned int, signed int, float (incl. float16); 1–64 bits,
  including sub-byte / n-bit normalization.
- Predictors 2 (horizontal) and 3 (floating-point).
- Windowed reads, interleaved or per-sample output, GDAL nodata fill.
- Geo helpers: origin, resolution, bounding box, tiepoints, GeoKey ids.
- RGB conversions: WhiteIsZero, BlackIsZero, Palette, CMYK, YCbCr, CIELab.

### Not yet supported

- JPEG (6/7), LERC (34887), WebP (50001). These are planned features (geotiff.js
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
| Deflate                   | ~0.8× (slower)        |

We beat the reference on most paths because the WASM core does tight typed
scatter loops instead of per-sample JS reads. The exception is **Deflate**: the
reference uses [pako](https://github.com/nodeca/pako), a heavily hand-tuned JS
inflate, whereas we use `std.compress.flate`. Decoding is CPU-bound there; the
decoder is otherwise allocation-light (one reusable decompression window per
read).

The TypeScript package runs all of this inside Web Workers, and the decoder is
stateless per call, so a worker **pool** scales near-linearly across
tiles/images.

## License

MIT (matching geotiff.js).
