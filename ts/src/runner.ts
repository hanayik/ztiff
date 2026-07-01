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

export class WasmRunner {
  private constructor(private readonly exports: Exports) {}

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

  close(handle: number): void {
    this.exports.gt_close(handle);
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
