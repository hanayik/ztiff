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

import { fromArrayBuffer as gtFromArrayBuffer, Pool } from "geotiff";
import {
  WasmRunner,
  fromArrayBuffer as zigFromArrayBuffer,
  GeoTIFFWorkerPool,
} from "@hanayik/zig-geotiff";
// Vite resolves the freshly-built WASM sitting next to the TS sources.
import wasmUrl from "../../ts/src/geotiff.wasm?url";

export interface LevelInfo {
  index: number;
  width: number;
  height: number;
  samples: number;
}

export type Rect = [number, number, number, number]; // [x0, y0, x1, y1]

export interface TileResult {
  /** Interleaved samples, row-major, `samples` per pixel. */
  data: Uint8Array | Uint8ClampedArray;
  width: number;
  height: number;
  samples: number;
}

export interface Engine {
  readonly name: string;
  /** Parse the file (already-fetched bytes) and return per-level metadata. */
  open(bytes: ArrayBuffer): Promise<LevelInfo[]>;
  /** Decode a single window from a pyramid level, interleaved. */
  readTile(level: number, window: Rect): Promise<TileResult>;
  close(): void;
}

export type EngineMode = "main" | "pool";

/** Fetch the WASM bytes once and cache the promise. */
let wasmBytesPromise: Promise<ArrayBuffer> | null = null;
function getWasmBytes(): Promise<ArrayBuffer> {
  if (!wasmBytesPromise) {
    wasmBytesPromise = fetch(wasmUrl).then((r) => r.arrayBuffer());
  }
  return wasmBytesPromise;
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

  async open(bytes: ArrayBuffer): Promise<LevelInfo[]> {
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

  async open(bytes: ArrayBuffer): Promise<LevelInfo[]> {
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
      ZigGeoTiffEngine.runnerPromise = (async () => {
        const wasmBytes = await (await fetch(wasmUrl)).arrayBuffer();
        return WasmRunner.init(wasmBytes);
      })();
    }
    return ZigGeoTiffEngine.runnerPromise;
  }

  async open(bytes: ArrayBuffer): Promise<LevelInfo[]> {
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

  async open(bytes: ArrayBuffer): Promise<LevelInfo[]> {
    const wasmBytes = await getWasmBytes();
    this.pool = await GeoTIFFWorkerPool.create(wasmBytes, {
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

/** Build the (geotiff.js, zig-geotiff) engine pair for a given mode. */
export function createEngines(mode: EngineMode, poolSize: number): [Engine, Engine] {
  if (mode === "pool") {
    return [new GeoTiffJsPoolEngine(poolSize), new ZigGeoTiffPoolEngine(poolSize)];
  }
  return [new GeoTiffJsEngine(), new ZigGeoTiffEngine()];
}
