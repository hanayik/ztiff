/**
 * Two decode engines behind one interface so the benchmark harness can drive
 * them identically:
 *
 *   - "geotiff.js"  — the reference npm `geotiff` package.
 *   - "zig-geotiff" — our pure-Zig WASM port (main-thread runner).
 *
 * Both expose: open(bytes) -> per-level metadata, and readTile(level, window)
 * returning an interleaved RGB(A-agnostic) Uint8Array of the decoded region.
 */

import { fromArrayBuffer as gtFromArrayBuffer, fromUrl as gtFromUrl, Pool } from "geotiff";
import {
  WasmRunner,
  fromArrayBuffer as zigFromArrayBuffer,
  fromUrl as zigFromUrl,
  GeoTIFFWorkerPool,
} from "@hanayik/zig-geotiff";
// The WASM is embedded in the package; no separate binary to fetch.

export interface LevelInfo {
  index: number;
  width: number;
  height: number;
  samples: number;
  /** TIFF PhotometricInterpretation (2=RGB, 6=YCbCr, ...). */
  photometric: number;
}

export type Rect = [number, number, number, number]; // [x0, y0, x1, y1]

/**
 * What an engine opens: either an already-downloaded buffer (whole file in
 * memory) or a URL that the engine streams from via HTTP Range requests.
 */
export type OpenSource =
  | { kind: "bytes"; bytes: ArrayBuffer }
  | { kind: "url"; url: string; fileSize?: number };

export interface TileResult {
  /** Interleaved samples, row-major, `samples` per pixel. */
  data: Uint8Array | Uint8ClampedArray;
  width: number;
  height: number;
  samples: number;
}

export interface Engine {
  readonly name: string;
  /** Parse the file and return per-level metadata. */
  open(source: OpenSource): Promise<LevelInfo[]>;
  /** Decode a single window from a pyramid level, interleaved. */
  readTile(level: number, window: Rect): Promise<TileResult>;
  close(): void;
}

export type EngineMode = "main" | "pool" | "stream" | "stream-pool";

/** Narrow an OpenSource to its buffer, or throw for the streaming engines. */
function requireBytes(name: string, source: OpenSource): ArrayBuffer {
  if (source.kind !== "bytes") {
    throw new Error(`${name}: this mode needs in-memory bytes`);
  }
  return source.bytes;
}

/** PhotometricInterpretation for either image type (our getter, or geotiff.js's
 *  fileDirectory tag). Defaults to 2 (RGB). */
function photometricOf(img: any): number {
  if (typeof img.getPhotometricInterpretation === "function") {
    return img.getPhotometricInterpretation();
  }
  return img.fileDirectory?.PhotometricInterpretation ?? 2;
}

/** Vite bundles the zig worker from the sibling TS package. */
function zigWorkerFactory(): Worker {
  return new Worker(new URL("../../ts/src/worker.ts", import.meta.url), { type: "module" });
}

/** Reference geotiff.js engine (main thread). */
export class GeoTiffJsEngine implements Engine {
  readonly name = "geotiff.js";
  private tiff: Awaited<ReturnType<typeof gtFromArrayBuffer>> | null = null;
  private images = new Map<number, any>();

  async open(source: OpenSource): Promise<LevelInfo[]> {
    const bytes = requireBytes(this.name, source);
    // geotiff.js keeps a reference to the buffer; give it its own copy.
    this.tiff = await gtFromArrayBuffer(bytes.slice(0));
    const count = await this.tiff.getImageCount();
    const levels: LevelInfo[] = [];
    for (let i = 0; i < count; i++) {
      const img = await this.tiff.getImage(i);
      this.images.set(i, img);
      levels.push({
        index: i,
        width: img.getWidth(),
        height: img.getHeight(),
        samples: img.getSamplesPerPixel(),
        photometric: photometricOf(img),
      });
    }
    return levels;
  }

  async readTile(level: number, window: Rect): Promise<TileResult> {
    const img = this.images.get(level) ?? (await this.tiff!.getImage(level));
    this.images.set(level, img);
    const data = (await img.readRasters({ window, interleave: true })) as any;
    return {
      data: data as Uint8Array,
      width: window[2] - window[0],
      height: window[3] - window[1],
      samples: img.getSamplesPerPixel(),
    };
  }

  close(): void {
    this.tiff = null;
    this.images.clear();
  }
}

/** geotiff.js engine using its Web Worker decode Pool (off main thread). */
export class GeoTiffJsPoolEngine implements Engine {
  readonly name = "geotiff.js";
  private tiff: Awaited<ReturnType<typeof gtFromArrayBuffer>> | null = null;
  private images = new Map<number, any>();
  private pool: Pool | null = null;

  constructor(private readonly poolSize: number) {}

  async open(source: OpenSource): Promise<LevelInfo[]> {
    const bytes = requireBytes(this.name, source);
    this.pool = new Pool(this.poolSize);
    this.tiff = await gtFromArrayBuffer(bytes.slice(0));
    const count = await this.tiff.getImageCount();
    const levels: LevelInfo[] = [];
    for (let i = 0; i < count; i++) {
      const img = await this.tiff.getImage(i);
      this.images.set(i, img);
      levels.push({
        index: i,
        width: img.getWidth(),
        height: img.getHeight(),
        samples: img.getSamplesPerPixel(),
        photometric: photometricOf(img),
      });
    }
    return levels;
  }

  async readTile(level: number, window: Rect): Promise<TileResult> {
    const img = this.images.get(level) ?? (await this.tiff!.getImage(level));
    this.images.set(level, img);
    const data = (await img.readRasters({
      window,
      interleave: true,
      pool: this.pool!,
    })) as any;
    return {
      data: data as Uint8Array,
      width: window[2] - window[0],
      height: window[3] - window[1],
      samples: img.getSamplesPerPixel(),
    };
  }

  close(): void {
    this.pool?.destroy();
    this.pool = null;
    this.tiff = null;
    this.images.clear();
  }
}

/** zig-geotiff WASM engine (main thread). */
export class ZigGeoTiffEngine implements Engine {
  readonly name = "zig-geotiff (WASM)";
  private static runnerPromise: Promise<WasmRunner> | null = null;
  private runner: WasmRunner | null = null;
  private tiff: Awaited<ReturnType<typeof zigFromArrayBuffer>> | null = null;
  private images = new Map<number, any>();

  private static async getRunner(): Promise<WasmRunner> {
    if (!ZigGeoTiffEngine.runnerPromise) {
      // Uses the WASM embedded in the package.
      ZigGeoTiffEngine.runnerPromise = WasmRunner.init();
    }
    return ZigGeoTiffEngine.runnerPromise;
  }

  async open(source: OpenSource): Promise<LevelInfo[]> {
    const bytes = requireBytes(this.name, source);
    this.runner = await ZigGeoTiffEngine.getRunner();
    this.tiff = await zigFromArrayBuffer(new Uint8Array(bytes.slice(0)), this.runner);
    const count = await this.tiff.getImageCount();
    const levels: LevelInfo[] = [];
    for (let i = 0; i < count; i++) {
      const img = await this.tiff.getImage(i);
      this.images.set(i, img);
      levels.push({
        index: i,
        width: img.getWidth(),
        height: img.getHeight(),
        samples: img.getSamplesPerPixel(),
        photometric: photometricOf(img),
      });
    }
    return levels;
  }

  async readTile(level: number, window: Rect): Promise<TileResult> {
    const img = this.images.get(level) ?? (await this.tiff!.getImage(level));
    this.images.set(level, img);
    const data = await img.readRasters({ window, interleave: true });
    return {
      data: data as Uint8Array,
      width: window[2] - window[0],
      height: window[3] - window[1],
      samples: img.getSamplesPerPixel(),
    };
  }

  close(): void {
    this.tiff?.close();
    this.tiff = null;
    this.images.clear();
  }
}

/** zig-geotiff engine using a pool of Web Workers, each with its own WASM. */
export class ZigGeoTiffPoolEngine implements Engine {
  readonly name = "zig-geotiff (WASM)";
  private pool: GeoTIFFWorkerPool | null = null;
  private tiff: Awaited<ReturnType<GeoTIFFWorkerPool["fromArrayBuffer"]>> | null = null;
  private images = new Map<number, any>();

  constructor(private readonly poolSize: number) {}

  async open(source: OpenSource): Promise<LevelInfo[]> {
    const bytes = requireBytes(this.name, source);
    // Workers use their embedded WASM (no bytes passed).
    this.pool = await GeoTIFFWorkerPool.create(undefined, {
      size: this.poolSize,
      workerFactory: zigWorkerFactory,
    });
    this.tiff = await this.pool.fromArrayBuffer(bytes.slice(0));

    // The pool exposes metadata per image; probe until the index is invalid
    // (out-of-range indices report width <= 0 from the WASM core).
    const levels: LevelInfo[] = [];
    for (let i = 0; ; i++) {
      const img = await this.tiff.getImage(i);
      if (!img.meta || img.meta.width <= 0) break;
      this.images.set(i, img);
      levels.push({
        index: i,
        width: img.meta.width,
        height: img.meta.height,
        samples: img.meta.samples,
        photometric: img.meta.photometric,
      });
    }
    return levels;
  }

  async readTile(level: number, window: Rect): Promise<TileResult> {
    const img = this.images.get(level) ?? (await this.tiff!.getImage(level));
    this.images.set(level, img);
    const res = await img.readRasters({ window, interleave: true });
    return {
      data: res.data[0] as Uint8Array,
      width: window[2] - window[0],
      height: window[3] - window[1],
      samples: res.samples,
    };
  }

  close(): void {
    // Best-effort: close handles, then tear down workers.
    this.tiff?.close().catch(() => {});
    this.pool?.destroy();
    this.pool = null;
    this.tiff = null;
    this.images.clear();
  }
}

/**
 * geotiff.js streaming engine: opens the file by URL and fetches only the byte
 * ranges each tile needs (HTTP Range requests, via geotiff.js's RemoteSource).
 */
export class GeoTiffJsStreamEngine implements Engine {
  readonly name = "geotiff.js";
  private tiff: Awaited<ReturnType<typeof gtFromUrl>> | null = null;
  private images = new Map<number, any>();

  async open(source: OpenSource): Promise<LevelInfo[]> {
    if (source.kind !== "url") throw new Error(`${this.name}: streaming needs a url`);
    this.tiff = await gtFromUrl(source.url);
    const count = await this.tiff.getImageCount();
    const levels: LevelInfo[] = [];
    for (let i = 0; i < count; i++) {
      const img = await this.tiff.getImage(i);
      this.images.set(i, img);
      levels.push({
        index: i,
        width: img.getWidth(),
        height: img.getHeight(),
        samples: img.getSamplesPerPixel(),
        photometric: photometricOf(img),
      });
    }
    return levels;
  }

  async readTile(level: number, window: Rect): Promise<TileResult> {
    const img = this.images.get(level) ?? (await this.tiff!.getImage(level));
    this.images.set(level, img);
    const data = (await img.readRasters({ window, interleave: true })) as any;
    return {
      data: data as Uint8Array,
      width: window[2] - window[0],
      height: window[3] - window[1],
      samples: img.getSamplesPerPixel(),
    };
  }

  close(): void {
    this.tiff = null;
    this.images.clear();
  }
}

/**
 * zig-geotiff streaming engine (main thread): opens by URL and streams tiles on
 * demand through the WASM range-fetch protocol. Only the tiles overlapping each
 * requested window are downloaded (once) — the whole file is never resident.
 */
export class ZigGeoTiffStreamEngine implements Engine {
  readonly name = "zig-geotiff (WASM)";
  private static runnerPromise: Promise<WasmRunner> | null = null;
  private runner: WasmRunner | null = null;
  private tiff: Awaited<ReturnType<typeof zigFromUrl>> | null = null;
  private images = new Map<number, any>();

  private static async getRunner(): Promise<WasmRunner> {
    if (!ZigGeoTiffStreamEngine.runnerPromise) {
      ZigGeoTiffStreamEngine.runnerPromise = WasmRunner.init();
    }
    return ZigGeoTiffStreamEngine.runnerPromise;
  }

  async open(source: OpenSource): Promise<LevelInfo[]> {
    if (source.kind !== "url") throw new Error(`${this.name}: streaming needs a url`);
    this.runner = await ZigGeoTiffStreamEngine.getRunner();
    this.tiff = await zigFromUrl(source.url, this.runner);
    const count = await this.tiff.getImageCount();
    const levels: LevelInfo[] = [];
    for (let i = 0; i < count; i++) {
      const img = await this.tiff.getImage(i);
      this.images.set(i, img);
      levels.push({
        index: i,
        width: img.getWidth(),
        height: img.getHeight(),
        samples: img.getSamplesPerPixel(),
        photometric: photometricOf(img),
      });
    }
    return levels;
  }

  async readTile(level: number, window: Rect): Promise<TileResult> {
    const img = this.images.get(level) ?? (await this.tiff!.getImage(level));
    this.images.set(level, img);
    const data = await img.readRasters({ window, interleave: true });
    return {
      data: data as Uint8Array,
      width: window[2] - window[0],
      height: window[3] - window[1],
      samples: img.getSamplesPerPixel(),
    };
  }

  close(): void {
    this.tiff?.close();
    this.tiff = null;
    this.images.clear();
  }
}

/**
 * geotiff.js streaming + Web Worker pool: the main-thread RemoteSource fetches
 * byte ranges (with block caching) while the decode Pool runs off-thread.
 */
export class GeoTiffJsStreamPoolEngine implements Engine {
  readonly name = "geotiff.js";
  private tiff: Awaited<ReturnType<typeof gtFromUrl>> | null = null;
  private images = new Map<number, any>();
  private pool: Pool | null = null;

  constructor(private readonly poolSize: number) {}

  async open(source: OpenSource): Promise<LevelInfo[]> {
    if (source.kind !== "url") throw new Error(`${this.name}: streaming needs a url`);
    this.pool = new Pool(this.poolSize);
    this.tiff = await gtFromUrl(source.url);
    const count = await this.tiff.getImageCount();
    const levels: LevelInfo[] = [];
    for (let i = 0; i < count; i++) {
      const img = await this.tiff.getImage(i);
      this.images.set(i, img);
      levels.push({
        index: i,
        width: img.getWidth(),
        height: img.getHeight(),
        samples: img.getSamplesPerPixel(),
        photometric: photometricOf(img),
      });
    }
    return levels;
  }

  async readTile(level: number, window: Rect): Promise<TileResult> {
    const img = this.images.get(level) ?? (await this.tiff!.getImage(level));
    this.images.set(level, img);
    const data = (await img.readRasters({ window, interleave: true, pool: this.pool! })) as any;
    return {
      data: data as Uint8Array,
      width: window[2] - window[0],
      height: window[3] - window[1],
      samples: img.getSamplesPerPixel(),
    };
  }

  close(): void {
    this.pool?.destroy();
    this.pool = null;
    this.tiff = null;
    this.images.clear();
  }
}

/**
 * zig-geotiff streaming across a Web Worker pool. Each worker opens the URL and
 * fetches + decodes the tiles routed to it, so network I/O and decode run in
 * parallel across cores with no thread holding the whole file.
 */
export class ZigGeoTiffStreamPoolEngine implements Engine {
  readonly name = "zig-geotiff (WASM)";
  private pool: GeoTIFFWorkerPool | null = null;
  private tiff: Awaited<ReturnType<GeoTIFFWorkerPool["fromUrl"]>> | null = null;
  private images = new Map<number, any>();

  constructor(private readonly poolSize: number) {}

  async open(source: OpenSource): Promise<LevelInfo[]> {
    if (source.kind !== "url") throw new Error(`${this.name}: streaming needs a url`);
    this.pool = await GeoTIFFWorkerPool.create(undefined, {
      size: this.poolSize,
      workerFactory: zigWorkerFactory,
    });
    this.tiff = await this.pool.fromUrl(source.url, source.fileSize);

    const levels: LevelInfo[] = [];
    for (let i = 0; ; i++) {
      const img = await this.tiff.getImage(i);
      if (!img.meta || img.meta.width <= 0) break;
      this.images.set(i, img);
      levels.push({
        index: i,
        width: img.meta.width,
        height: img.meta.height,
        samples: img.meta.samples,
        photometric: img.meta.photometric,
      });
    }
    return levels;
  }

  async readTile(level: number, window: Rect): Promise<TileResult> {
    const img = this.images.get(level) ?? (await this.tiff!.getImage(level));
    this.images.set(level, img);
    const res = await img.readRasters({ window, interleave: true });
    return {
      data: res.data[0] as Uint8Array,
      width: window[2] - window[0],
      height: window[3] - window[1],
      samples: res.samples,
    };
  }

  close(): void {
    this.tiff?.close().catch(() => {});
    this.pool?.destroy();
    this.pool = null;
    this.tiff = null;
    this.images.clear();
  }
}

/** Build the (geotiff.js, zig-geotiff) engine pair for a given mode. */
export function createEngines(mode: EngineMode, poolSize: number): [Engine, Engine] {
  if (mode === "pool") {
    return [new GeoTiffJsPoolEngine(poolSize), new ZigGeoTiffPoolEngine(poolSize)];
  }
  if (mode === "stream") {
    return [new GeoTiffJsStreamEngine(), new ZigGeoTiffStreamEngine()];
  }
  if (mode === "stream-pool") {
    return [new GeoTiffJsStreamPoolEngine(poolSize), new ZigGeoTiffStreamPoolEngine(poolSize)];
  }
  return [new GeoTiffJsEngine(), new ZigGeoTiffEngine()];
}
