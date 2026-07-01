/**
 * Low-level binding to the zig-geotiff WASM reactor.
 *
 * Wraps the `gt_*` exports (see `src/wasm.zig`) with a small, typed surface.
 * WASM linear memory can grow across calls, so every accessor re-derives its
 * views from `memory.buffer` after invoking an export.
 *
 * The compiled module is embedded (base64) in `wasm-inline.ts`, so callers can
 * omit the WASM source entirely and the runner falls back to the bundled bytes.
 */

import { wasmBytes } from "./wasm-inline";

export type DType =
  | "uint8"
  | "int8"
  | "uint16"
  | "int16"
  | "uint32"
  | "int32"
  | "float32"
  | "float64";

const DTYPE_BY_CODE: DType[] = [
  "uint8",
  "int8",
  "uint16",
  "int16",
  "uint32",
  "int32",
  "float32",
  "float64",
];

export type TypedArray =
  | Uint8Array
  | Int8Array
  | Uint16Array
  | Int16Array
  | Uint32Array
  | Int32Array
  | Float32Array
  | Float64Array;

function makeView(buffer: ArrayBuffer, dtype: DType, ptr: number, len: number): TypedArray {
  switch (dtype) {
    case "uint8":
      return new Uint8Array(buffer, ptr, len).slice();
    case "int8":
      return new Int8Array(buffer, ptr, len).slice();
    case "uint16":
      return new Uint16Array(buffer, ptr, len).slice();
    case "int16":
      return new Int16Array(buffer, ptr, len).slice();
    case "uint32":
      return new Uint32Array(buffer, ptr, len).slice();
    case "int32":
      return new Int32Array(buffer, ptr, len).slice();
    case "float32":
      return new Float32Array(buffer, ptr, len).slice();
    case "float64":
      return new Float64Array(buffer, ptr, len).slice();
  }
}

interface Exports {
  memory: WebAssembly.Memory;
  gt_alloc(len: number): number;
  gt_free(ptr: number, len: number): void;
  gt_open(ptr: number, len: number): number;
  gt_close(handle: number): void;
  gt_image_count(handle: number): number;
  gt_width(handle: number, index: number): number;
  gt_height(handle: number, index: number): number;
  gt_samples(handle: number, index: number): number;
  gt_tiled(handle: number, index: number): number;
  gt_planar(handle: number, index: number): number;
  gt_compression(handle: number, index: number): number;
  gt_predictor(handle: number, index: number): number;
  gt_photometric(handle: number, index: number): number;
  gt_bits_per_sample(handle: number, index: number, sample: number): number;
  gt_sample_format(handle: number, index: number, sample: number): number;
  gt_bbox(handle: number, index: number, out: number): number;
  gt_resolution(handle: number, index: number, out: number): number;
  gt_origin(handle: number, index: number, out: number): number;
  gt_read_rasters(
    handle: number,
    index: number,
    x0: number,
    y0: number,
    x1: number,
    y1: number,
    interleave: number,
  ): number;
  gt_read_rgb(handle: number, index: number, x0: number, y0: number, x1: number, y1: number): number;
  gt_stream_open(fileSize: number): number;
  gt_stream_add_chunk(handle: number, offset: number, ptr: number, len: number): number;
  gt_stream_parse(handle: number): number;
  gt_stream_needed_offset(handle: number): number;
  gt_stream_needed_len(handle: number): number;
  gt_stream_reset(handle: number): number;
  gt_tile_width(handle: number, index: number): number;
  gt_tile_height(handle: number, index: number): number;
  gt_tile_range(
    handle: number,
    index: number,
    x: number,
    y: number,
    sample: number,
    out: number,
  ): number;
  gt_result_width(): number;
  gt_result_height(): number;
  gt_result_samples(): number;
  gt_result_interleaved(): number;
  gt_result_array_count(): number;
  gt_result_dtype(i: number): number;
  gt_result_len(i: number): number;
  gt_result_ptr(i: number): number;
}

export interface RasterResult {
  width: number;
  height: number;
  samples: number;
  interleaved: boolean;
  /** One entry when interleaved, otherwise one per requested sample. */
  data: TypedArray[];
}

/**
 * Fetch `length` bytes starting at `offset` (an HTTP Range request, a
 * `File.slice().arrayBuffer()`, an `fs` read, ...). Must resolve to exactly
 * `length` bytes. This is the streaming equivalent of geotiff.js's
 * `Source.fetch`.
 */
export type RangeFetcher = (offset: number, length: number) => Promise<Uint8Array>;

/** Result code returned by the WASM reactor meaning "fetch a range and retry". */
const NEED_MORE = -20;

export class WasmRunner {
  private constructor(private readonly exports: Exports) {}

  /** Per-streaming-handle set of already-staged chunk offsets (dedup). */
  private readonly staged = new Map<number, Set<number>>();
  /**
   * Coalesce tile ranges whose gap is <= this many bytes into one fetch, and
   * cap a coalesced fetch at `maxCoalescedBytes`. Trades a little extra
   * bandwidth for far fewer HTTP round-trips (mirrors geotiff.js BlockedSource).
   */
  coalesceGapBytes = 16 * 1024;
  maxCoalescedBytes = 4 * 1024 * 1024;

  static async init(
    wasmSource?: ArrayBuffer | Uint8Array | WebAssembly.Module,
  ): Promise<WasmRunner> {
    const source = wasmSource ?? wasmBytes();
    let module: WebAssembly.Module;
    if (source instanceof Uint8Array) {
      module = await WebAssembly.compile(source as BufferSource);
    } else if (source instanceof ArrayBuffer) {
      module = await WebAssembly.compile(source);
    } else {
      module = source; // already a WebAssembly.Module
    }
    const instance = await WebAssembly.instantiate(module, {});
    return new WasmRunner(instance.exports as unknown as Exports);
  }

  /** Synchronous instantiation (Node/Bun). Convenient for tests/tooling. */
  static initSync(
    wasmSource?: ArrayBuffer | Uint8Array | WebAssembly.Module,
  ): WasmRunner {
    const source = wasmSource ?? wasmBytes();
    let module: WebAssembly.Module;
    if (source instanceof Uint8Array) {
      module = new WebAssembly.Module(source as BufferSource);
    } else if (source instanceof ArrayBuffer) {
      module = new WebAssembly.Module(source);
    } else {
      module = source; // already a WebAssembly.Module
    }
    const instance = new WebAssembly.Instance(module, {});
    return new WasmRunner(instance.exports as unknown as Exports);
  }

  /** Stage `bytes` into WASM memory and parse. Returns a handle. */
  open(bytes: Uint8Array): number {
    const e = this.exports;
    const ptr = e.gt_alloc(bytes.length) >>> 0; // wasm pointer is unsigned
    if (ptr === 0) throw new Error("gt_alloc failed");
    new Uint8Array(e.memory.buffer, ptr, bytes.length).set(bytes);
    const handle = e.gt_open(ptr, bytes.length); // takes ownership of ptr
    if (handle < 0) throw new Error("gt_open failed (invalid TIFF?)");
    return handle;
  }

  /**
   * Open a file in *streaming* mode: only the byte ranges needed for metadata
   * (and, later, for each `readRastersStream`) are fetched via `fetch`. Ideal
   * for gigapixel / whole-slide images where the whole file must not be
   * resident. Returns a handle usable with all the metadata getters and
   * `readRastersStream`.
   */
  async openStream(fileSize: number, fetch: RangeFetcher): Promise<number> {
    const e = this.exports;
    const handle = e.gt_stream_open(fileSize);
    if (handle < 0) throw new Error("gt_stream_open failed");
    // Drive the parse: each `need-more` asks for exactly one range; fetch it,
    // stage it, and retry until the metadata is fully parsed.
    for (;;) {
      const code = e.gt_stream_parse(handle);
      if (code === 0) break;
      if (code === 1) {
        await this.fetchNeeded(handle, fetch);
        continue;
      }
      this.close(handle);
      throw new Error(`gt_stream_parse failed (code ${code})`);
    }
    return handle;
  }

  /** Fetch the range the core last reported as missing and stage it. */
  private async fetchNeeded(handle: number, fetch: RangeFetcher): Promise<void> {
    const e = this.exports;
    const offset = e.gt_stream_needed_offset(handle);
    const length = e.gt_stream_needed_len(handle);
    await this.stageChunk(handle, offset, length, fetch);
  }

  /** Fetch `[offset, offset+length)` and register it as a resident chunk. */
  private async stageChunk(
    handle: number,
    offset: number,
    length: number,
    fetch: RangeFetcher,
  ): Promise<void> {
    const e = this.exports;
    const bytes = await fetch(offset, length);
    if (bytes.length < length) {
      throw new Error(`fetch returned ${bytes.length} bytes, expected ${length}`);
    }
    const ptr = e.gt_alloc(length) >>> 0;
    if (ptr === 0) throw new Error("gt_alloc failed");
    new Uint8Array(e.memory.buffer, ptr, length).set(bytes.subarray(0, length));
    const rc = e.gt_stream_add_chunk(handle, offset, ptr, length);
    if (rc !== 0) {
      e.gt_free(ptr, length);
      throw new Error(`gt_stream_add_chunk failed (code ${rc})`);
    }
  }

  tileWidth(handle: number, index: number): number {
    return this.exports.gt_tile_width(handle, index);
  }
  tileHeight(handle: number, index: number): number {
    return this.exports.gt_tile_height(handle, index);
  }

  /** Absolute file byte range of the tile/strip for grid cell (x, y). */
  tileRange(
    handle: number,
    index: number,
    x: number,
    y: number,
    sample = 0,
  ): { offset: number; byteCount: number } {
    const e = this.exports;
    const out = e.gt_alloc(2 * 8) >>> 0;
    if (out === 0) throw new Error("gt_alloc failed");
    try {
      const code = e.gt_tile_range(handle, index, x, y, sample, out);
      if (code !== 0) throw new Error(`gt_tile_range failed (code ${code})`);
      const view = new Float64Array(e.memory.buffer, out, 2);
      return { offset: view[0], byteCount: view[1] };
    } finally {
      e.gt_free(out, 2 * 8);
    }
  }

  close(handle: number): void {
    this.exports.gt_close(handle);
    this.staged.delete(handle);
  }

  /**
   * Free a streaming handle's staged tile chunks (keeping parsed metadata).
   * Used by hosts with their own shared cache (the worker pool) to bound
   * per-handle memory: after each read the tiles are dropped and re-supplied
   * from the shared cache on the next read.
   */
  resetStream(handle: number): void {
    this.exports.gt_stream_reset(handle);
    this.staged.delete(handle);
  }

  imageCount(handle: number): number {
    return this.exports.gt_image_count(handle);
  }

  width(handle: number, index: number): number {
    return this.exports.gt_width(handle, index);
  }
  height(handle: number, index: number): number {
    return this.exports.gt_height(handle, index);
  }
  samples(handle: number, index: number): number {
    return this.exports.gt_samples(handle, index);
  }
  isTiled(handle: number, index: number): boolean {
    return this.exports.gt_tiled(handle, index) === 1;
  }
  planarConfiguration(handle: number, index: number): number {
    return this.exports.gt_planar(handle, index);
  }
  compression(handle: number, index: number): number {
    return this.exports.gt_compression(handle, index);
  }
  predictor(handle: number, index: number): number {
    return this.exports.gt_predictor(handle, index);
  }
  photometric(handle: number, index: number): number {
    return this.exports.gt_photometric(handle, index);
  }
  bitsPerSample(handle: number, index: number, sample: number): number {
    return this.exports.gt_bits_per_sample(handle, index, sample);
  }
  sampleFormat(handle: number, index: number, sample: number): number {
    return this.exports.gt_sample_format(handle, index, sample);
  }

  private readVec(
    fn: (handle: number, index: number, out: number) => number,
    handle: number,
    index: number,
    n: number,
  ): number[] | null {
    const e = this.exports;
    const out = e.gt_alloc(n * 8) >>> 0;
    if (out === 0) throw new Error("gt_alloc failed");
    try {
      const code = fn.call(e, handle, index, out);
      if (code !== 0) return null;
      const view = new Float64Array(e.memory.buffer, out, n);
      return Array.from(view);
    } finally {
      e.gt_free(out, n * 8);
    }
  }

  boundingBox(handle: number, index: number): number[] | null {
    return this.readVec(this.exports.gt_bbox, handle, index, 4);
  }
  resolution(handle: number, index: number): number[] | null {
    return this.readVec(this.exports.gt_resolution, handle, index, 3);
  }
  origin(handle: number, index: number): number[] | null {
    return this.readVec(this.exports.gt_origin, handle, index, 3);
  }

  readRasters(
    handle: number,
    index: number,
    opts: { window?: [number, number, number, number]; interleave?: boolean } = {},
  ): RasterResult {
    const e = this.exports;
    const w = opts.window ?? [-1, -1, -1, -1];
    const code = e.gt_read_rasters(
      handle,
      index,
      w[0],
      w[1],
      w[2],
      w[3],
      opts.interleave ? 1 : 0,
    );
    if (code !== 0) throw new Error(`gt_read_rasters failed (code ${code})`);
    return this.collectResult();
  }

  /**
   * Streaming read: like `readRasters`, but any tile bytes not yet resident are
   * fetched via `fetch` and the read is retried until it completes. Use with a
   * handle from `openStream`. For a tiled viewer, read one tile-sized window at
   * a time so each call fetches (at most) the tiles it overlaps.
   */
  async readRastersStream(
    handle: number,
    index: number,
    fetch: RangeFetcher,
    opts: { window?: [number, number, number, number]; interleave?: boolean } = {},
  ): Promise<RasterResult> {
    const e = this.exports;
    const w = opts.window ?? [-1, -1, -1, -1];
    // Prefetch every tile/strip overlapping the window in one batch so the
    // decode runs in a single pass (otherwise each missing tile would restart
    // the whole read via the need-more loop — O(tiles^2)).
    await this.prefetchWindow(handle, index, w, fetch);
    for (;;) {
      const code = e.gt_read_rasters(
        handle,
        index,
        w[0],
        w[1],
        w[2],
        w[3],
        opts.interleave ? 1 : 0,
      );
      if (code === 0) break;
      if (code === NEED_MORE) {
        await this.fetchNeeded(handle, fetch);
        continue;
      }
      throw new Error(`gt_read_rasters failed (code ${code})`);
    }
    return this.collectResult();
  }

  /**
   * Fetch (and stage) every tile/strip that intersects `window` for image
   * `index`. Ranges already resident are skipped by the core; sparse blocks
   * (byteCount 0) need no bytes. This is the streaming fast path a tiled viewer
   * relies on: exactly the visible tiles are downloaded, once.
   */
  async prefetchWindow(
    handle: number,
    index: number,
    window: [number, number, number, number],
    fetch: RangeFetcher,
  ): Promise<void> {
    const iw = this.width(handle, index);
    const ih = this.height(handle, index);
    const tw = this.tileWidth(handle, index);
    const th = this.tileHeight(handle, index);
    if (tw <= 0 || th <= 0) return;

    const whole = window[0] < 0 && window[1] < 0 && window[2] < 0 && window[3] < 0;
    const x0 = whole ? 0 : Math.max(0, window[0]);
    const y0 = whole ? 0 : Math.max(0, window[1]);
    const x1 = whole ? iw : Math.min(iw, window[2]);
    const y1 = whole ? ih : Math.min(ih, window[3]);
    if (x1 <= x0 || y1 <= y0) return;

    const tx0 = Math.floor(x0 / tw);
    const tx1 = Math.ceil(x1 / tw);
    const ty0 = Math.floor(y0 / th);
    const ty1 = Math.ceil(y1 / th);

    // planar==2 stores one plane per sample, so tiles differ per sample.
    const planes = this.planarConfiguration(handle, index) === 2
      ? this.samples(handle, index)
      : 1;

    let stagedSet = this.staged.get(handle);
    if (!stagedSet) {
      stagedSet = new Set<number>();
      this.staged.set(handle, stagedSet);
    }

    // Gather unique, non-sparse ranges we haven't already fetched.
    const seen = new Set<number>();
    const ranges: { offset: number; byteCount: number }[] = [];
    for (let s = 0; s < planes; s++) {
      for (let ty = ty0; ty < ty1; ty++) {
        for (let tx = tx0; tx < tx1; tx++) {
          const r = this.tileRange(handle, index, tx, ty, s);
          if (r.byteCount <= 0 || seen.has(r.offset) || stagedSet.has(r.offset)) continue;
          seen.add(r.offset);
          ranges.push(r);
        }
      }
    }
    if (ranges.length === 0) return;

    // Coalesce adjacent ranges into one fetch (fewer round-trips), then fetch
    // the merged ranges in parallel. Each merged chunk covers several tiles;
    // the core's SliceStore serves every tile out of it.
    ranges.sort((a, b) => a.offset - b.offset);
    interface Merged { offset: number; length: number; offsets: number[] }
    const merged: Merged[] = [];
    for (const r of ranges) {
      const last = merged[merged.length - 1];
      const end = r.offset + r.byteCount;
      if (
        last &&
        r.offset - (last.offset + last.length) <= this.coalesceGapBytes &&
        end - last.offset <= this.maxCoalescedBytes
      ) {
        last.length = end - last.offset;
        last.offsets.push(r.offset);
      } else {
        merged.push({ offset: r.offset, length: r.byteCount, offsets: [r.offset] });
      }
    }

    await Promise.all(
      merged.map(async (m) => {
        await this.stageChunk(handle, m.offset, m.length, fetch);
        for (const off of m.offsets) stagedSet!.add(off);
      }),
    );
  }

  /**
   * Read the window as display-ready interleaved RGB (Uint8, 3 samples/pixel),
   * applying the PhotometricInterpretation (RGB / greyscale / palette / CMYK /
   * YCbCr / CIELab). Returns a single-array RasterResult (dtype uint8).
   */
  readRGB(
    handle: number,
    index: number,
    opts: { window?: [number, number, number, number] } = {},
  ): RasterResult {
    const e = this.exports;
    const w = opts.window ?? [-1, -1, -1, -1];
    const code = e.gt_read_rgb(handle, index, w[0], w[1], w[2], w[3]);
    if (code !== 0) throw new Error(`gt_read_rgb failed (code ${code})`);
    return this.collectResult();
  }

  /** Streaming counterpart of `readRGB` (prefetch tiles, retry on need-more). */
  async readRGBStream(
    handle: number,
    index: number,
    fetch: RangeFetcher,
    opts: { window?: [number, number, number, number] } = {},
  ): Promise<RasterResult> {
    const e = this.exports;
    const w = opts.window ?? [-1, -1, -1, -1];
    await this.prefetchWindow(handle, index, w, fetch);
    for (;;) {
      const code = e.gt_read_rgb(handle, index, w[0], w[1], w[2], w[3]);
      if (code === 0) break;
      if (code === NEED_MORE) {
        await this.fetchNeeded(handle, fetch);
        continue;
      }
      throw new Error(`gt_read_rgb failed (code ${code})`);
    }
    return this.collectResult();
  }

  /** Read the currently-staged raster result out of WASM memory. */
  private collectResult(): RasterResult {
    const e = this.exports;
    const count = e.gt_result_array_count();
    const data: TypedArray[] = [];
    for (let i = 0; i < count; i++) {
      const dtype = DTYPE_BY_CODE[e.gt_result_dtype(i)];
      const len = e.gt_result_len(i);
      const ptr = e.gt_result_ptr(i) >>> 0;
      data.push(makeView(e.memory.buffer, dtype, ptr, len));
    }
    return {
      width: e.gt_result_width(),
      height: e.gt_result_height(),
      samples: e.gt_result_samples(),
      interleaved: e.gt_result_interleaved() === 1,
      data,
    };
  }
}
