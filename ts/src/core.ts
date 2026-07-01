/**
 * High-level API mirroring geotiff.js, backed by the zig-geotiff WASM core.
 *
 * Usage parallels geotiff.js:
 *
 *   const gt = await fromArrayBuffer(buffer, runner);
 *   const image = await gt.getImage();
 *   const data = await image.readRasters();        // TypedArray[] + width/height
 *   const rgb  = await image.readRGB();            // interleaved Uint8
 *
 * Methods are async to stay drop-in compatible with geotiff.js even though the
 * WASM core executes synchronously.
 */

import { WasmRunner, type RasterResult, type TypedArray } from "./runner";

/**
 * Lazily-created runner backed by the embedded WASM, shared across all
 * `fromArrayBuffer` calls that don't pass their own runner.
 */
let defaultRunner: Promise<WasmRunner> | null = null;
function getDefaultRunner(): Promise<WasmRunner> {
  if (!defaultRunner) defaultRunner = WasmRunner.init();
  return defaultRunner;
}

export interface ReadRastersOptions {
  window?: [number, number, number, number];
  samples?: number[];
  interleave?: boolean;
}

/** Result of readRasters: the array list decorated with dimensions. */
export type ReadRastersResult = TypedArray[] & { width: number; height: number };
export type InterleavedResult = TypedArray & { width: number; height: number };

export class ZigGeoTIFFImage {
  constructor(
    private readonly runner: WasmRunner,
    private readonly handle: number,
    private readonly index: number,
  ) {}

  getWidth(): number {
    return this.runner.width(this.handle, this.index);
  }
  getHeight(): number {
    return this.runner.height(this.handle, this.index);
  }
  getSamplesPerPixel(): number {
    return this.runner.samples(this.handle, this.index);
  }
  getBitsPerSample(sample = 0): number {
    return this.runner.bitsPerSample(this.handle, this.index, sample);
  }
  getSampleFormat(sample = 0): number {
    return this.runner.sampleFormat(this.handle, this.index, sample);
  }
  getPhotometricInterpretation(): number {
    return this.runner.photometric(this.handle, this.index);
  }
  getCompression(): number {
    return this.runner.compression(this.handle, this.index);
  }

  getOrigin(): number[] {
    const o = this.runner.origin(this.handle, this.index);
    if (!o) throw new Error("The image does not have an affine transformation.");
    return o;
  }
  getResolution(): number[] {
    const r = this.runner.resolution(this.handle, this.index);
    if (!r) throw new Error("The image does not have an affine transformation.");
    return r;
  }
  getBoundingBox(): number[] {
    const b = this.runner.boundingBox(this.handle, this.index);
    if (!b) throw new Error("The image does not have an affine transformation.");
    return b;
  }

  async readRasters(
    options: ReadRastersOptions & { interleave: true },
  ): Promise<InterleavedResult>;
  async readRasters(options?: ReadRastersOptions): Promise<ReadRastersResult>;
  async readRasters(
    options: ReadRastersOptions = {},
  ): Promise<ReadRastersResult | InterleavedResult> {
    const res: RasterResult = this.runner.readRasters(this.handle, this.index, {
      window: options.window,
      interleave: options.interleave,
    });

    // Optionally narrow to a requested sample subset (the core currently
    // returns all samples; geotiff.js supports a `samples` selection).
    let arrays = res.data;
    if (options.samples && !options.interleave) {
      arrays = options.samples.map((s) => res.data[s]);
    }

    if (options.interleave) {
      const out = arrays[0] as InterleavedResult;
      out.width = res.width;
      out.height = res.height;
      return out;
    }
    const out = arrays as unknown as ReadRastersResult;
    out.width = res.width;
    out.height = res.height;
    return out;
  }
}

export class ZigGeoTIFF {
  constructor(
    private readonly runner: WasmRunner,
    private readonly handle: number,
  ) {}

  static async fromArrayBuffer(
    buffer: ArrayBuffer | Uint8Array,
    runner?: WasmRunner,
  ): Promise<ZigGeoTIFF> {
    const rt = runner ?? (await getDefaultRunner());
    const bytes = buffer instanceof Uint8Array ? buffer : new Uint8Array(buffer);
    const handle = rt.open(bytes);
    return new ZigGeoTIFF(rt, handle);
  }

  async getImageCount(): Promise<number> {
    return this.runner.imageCount(this.handle);
  }

  async getImage(index = 0): Promise<ZigGeoTIFFImage> {
    return new ZigGeoTIFFImage(this.runner, this.handle, index);
  }

  /** Release the underlying WASM resources. */
  close(): void {
    this.runner.close(this.handle);
  }
}

/**
 * Convenience: mirror geotiff.js `fromArrayBuffer`. The `runner` is optional —
 * when omitted, a shared runner backed by the embedded WASM is used.
 */
export async function fromArrayBuffer(
  buffer: ArrayBuffer | Uint8Array,
  runner?: WasmRunner,
): Promise<ZigGeoTIFF> {
  return ZigGeoTIFF.fromArrayBuffer(buffer, runner);
}
