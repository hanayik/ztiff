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

import { WasmRunner, type RasterResult, type TypedArray, type RangeFetcher } from "./runner";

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
    /** Present in streaming mode: fetches tile bytes on demand. */
    private readonly fetch?: RangeFetcher,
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
  /** Tile width in pixels (image width for stripped images). */
  getTileWidth(): number {
    return this.runner.tileWidth(this.handle, this.index);
  }
  /** Tile height in pixels (RowsPerStrip for stripped images). */
  getTileHeight(): number {
    return this.runner.tileHeight(this.handle, this.index);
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
    const res: RasterResult = this.fetch
      ? await this.runner.readRastersStream(this.handle, this.index, this.fetch, {
          window: options.window,
          interleave: options.interleave,
        })
      : this.runner.readRasters(this.handle, this.index, {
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

  /**
   * Read the image (or `window`) as display-ready interleaved RGB — a single
   * `Uint8Array` of 3 samples/pixel with the PhotometricInterpretation applied
   * (RGB / greyscale / palette / CMYK / YCbCr / CIELab). Mirrors geotiff.js's
   * `readRGB`. Ideal for painting straight to a canvas.
   */
  async readRGB(
    options: { window?: [number, number, number, number] } = {},
  ): Promise<InterleavedResult> {
    const res: RasterResult = this.fetch
      ? await this.runner.readRGBStream(this.handle, this.index, this.fetch, {
          window: options.window,
        })
      : this.runner.readRGB(this.handle, this.index, { window: options.window });
    const out = res.data[0] as InterleavedResult;
    out.width = res.width;
    out.height = res.height;
    return out;
  }
}

export class ZigGeoTIFF {
  constructor(
    private readonly runner: WasmRunner,
    private readonly handle: number,
    /** Present in streaming mode: fetches byte ranges on demand. */
    private readonly fetch?: RangeFetcher,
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

  /**
   * Open a (Geo)TIFF in *streaming* mode. Only the byte ranges required for
   * metadata and each `readRasters` are fetched via `fetch` — the whole file is
   * never resident, so this scales to gigapixel / whole-slide images backing a
   * tiled viewer. Mirrors geotiff.js's source-driven reading, adapted to the
   * synchronous WASM boundary (the fetch is orchestrated from JS).
   *
   * @param fetch   fetches exactly `length` bytes at `offset`.
   * @param fileSize total file size in bytes (from a HEAD request / `File.size`).
   */
  static async fromSource(
    fetch: RangeFetcher,
    fileSize: number,
    runner?: WasmRunner,
  ): Promise<ZigGeoTIFF> {
    const rt = runner ?? (await getDefaultRunner());
    const handle = await rt.openStream(fileSize, fetch);
    return new ZigGeoTIFF(rt, handle, fetch);
  }

  /** Stream from a URL using HTTP Range requests. */
  static async fromUrl(
    url: string,
    runner?: WasmRunner,
    init?: RequestInit,
  ): Promise<ZigGeoTIFF> {
    const head = await fetch(url, { ...init, method: "HEAD" });
    const len = Number(head.headers.get("content-length"));
    if (!Number.isFinite(len) || len <= 0) {
      throw new Error("could not determine file size (missing Content-Length)");
    }
    const fetcher: RangeFetcher = async (offset, length) => {
      const res = await fetch(url, {
        ...init,
        headers: { ...(init?.headers ?? {}), Range: `bytes=${offset}-${offset + length - 1}` },
      });
      if (!res.ok) throw new Error(`range fetch failed: ${res.status}`);
      return new Uint8Array(await res.arrayBuffer());
    };
    return ZigGeoTIFF.fromSource(fetcher, len, runner);
  }

  /** Stream from a `Blob`/`File` (e.g. a drag-and-dropped slide) via `slice`. */
  static async fromBlob(blob: Blob, runner?: WasmRunner): Promise<ZigGeoTIFF> {
    const fetcher: RangeFetcher = async (offset, length) => {
      const buf = await blob.slice(offset, offset + length).arrayBuffer();
      return new Uint8Array(buf);
    };
    return ZigGeoTIFF.fromSource(fetcher, blob.size, runner);
  }

  async getImageCount(): Promise<number> {
    return this.runner.imageCount(this.handle);
  }

  async getImage(index = 0): Promise<ZigGeoTIFFImage> {
    return new ZigGeoTIFFImage(this.runner, this.handle, index, this.fetch);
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

/** Stream a (Geo)TIFF via a custom range fetcher. See `ZigGeoTIFF.fromSource`. */
export async function fromSource(
  fetch: RangeFetcher,
  fileSize: number,
  runner?: WasmRunner,
): Promise<ZigGeoTIFF> {
  return ZigGeoTIFF.fromSource(fetch, fileSize, runner);
}

/** Stream a (Geo)TIFF from a URL using HTTP Range requests. */
export async function fromUrl(
  url: string,
  runner?: WasmRunner,
  init?: RequestInit,
): Promise<ZigGeoTIFF> {
  return ZigGeoTIFF.fromUrl(url, runner, init);
}

/** Stream a (Geo)TIFF from a `Blob`/`File` via `slice`. */
export async function fromBlob(blob: Blob, runner?: WasmRunner): Promise<ZigGeoTIFF> {
  return ZigGeoTIFF.fromBlob(blob, runner);
}
