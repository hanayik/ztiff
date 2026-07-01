/**
 * Main-thread client and worker pool for zig-geotiff.
 *
 * Decoding runs entirely inside Web Workers (each owning its own WASM
 * instance), keeping the main thread free. A `GeoTIFFWorkerPool` spawns N
 * workers; a file is opened on every worker, and `readRasters` calls are routed
 * to the least-busy worker so independent tiles/images decode in parallel.
 *
 * Worker creation differs across bundlers/runtimes, so the pool accepts a
 * `workerFactory`. The default targets the compiled `./worker.js` next to this
 * module via `import.meta.url`.
 */

import type { TypedArray, DType } from "./runner";

const CTORS: Record<string, new (buf: ArrayBuffer) => TypedArray> = {
  Uint8Array,
  Int8Array,
  Uint16Array,
  Int16Array,
  Uint32Array,
  Int32Array,
  Float32Array,
  Float64Array,
};

export interface ImageMeta {
  width: number;
  height: number;
  samples: number;
  tiled: boolean;
  planarConfiguration: number;
  compression: number;
  predictor: number;
  photometric: number;
  bitsPerSample: number;
  sampleFormat: number;
  boundingBox: number[] | null;
  resolution: number[] | null;
  origin: number[] | null;
}

export interface ReadRastersResult {
  width: number;
  height: number;
  samples: number;
  interleaved: boolean;
  data: TypedArray[];
}

interface Pending {
  resolve: (value: any) => void;
  reject: (err: Error) => void;
}

/** Wraps a single worker with a request/response (by id) protocol. */
class WorkerConnection {
  private nextId = 1;
  private pending = new Map<number, Pending>();
  inflight = 0;

  constructor(private readonly worker: Worker) {
    this.worker.onmessage = (ev: MessageEvent) => {
      const { id, ok, error, ...rest } = ev.data;
      const p = this.pending.get(id);
      if (!p) return;
      this.pending.delete(id);
      if (ok) p.resolve(rest);
      else p.reject(new Error(error));
    };
    this.worker.onerror = (ev) => {
      for (const p of this.pending.values()) p.reject(new Error(ev.message ?? "worker error"));
      this.pending.clear();
    };
  }

  private send<T>(msg: Record<string, unknown>, transfer: Transferable[] = []): Promise<T> {
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.worker.postMessage({ ...msg, id }, transfer);
    });
  }

  init(wasm?: ArrayBuffer): Promise<void> {
    // Copy (no transfer) so every worker can receive the same bytes. When
    // `wasm` is omitted, workers use the WASM embedded in their own bundle.
    return this.send({ type: "init", wasm }).then(() => undefined);
  }

  async open(bytes: ArrayBuffer): Promise<number> {
    const r = await this.send<{ handle: number }>({ type: "open", bytes }, [bytes]);
    return r.handle;
  }

  async meta(handle: number, index: number): Promise<ImageMeta> {
    const r = await this.send<{ meta: ImageMeta }>({ type: "meta", handle, index });
    return r.meta;
  }

  async readRasters(
    handle: number,
    index: number,
    opts: { window?: [number, number, number, number]; interleave?: boolean },
  ): Promise<ReadRastersResult> {
    this.inflight++;
    try {
      const r = await this.send<{ raster: any }>({
        type: "readRasters",
        handle,
        index,
        window: opts.window,
        interleave: opts.interleave,
      });
      const raster = r.raster;
      const data: TypedArray[] = raster.buffers.map(
        (buf: ArrayBuffer, i: number) => new CTORS[raster.dtypes[i]](buf),
      );
      return {
        width: raster.width,
        height: raster.height,
        samples: raster.samples,
        interleaved: raster.interleaved,
        data,
      };
    } finally {
      this.inflight--;
    }
  }

  close(handle: number): Promise<void> {
    return this.send({ type: "close", handle }).then(() => undefined);
  }

  terminate(): void {
    this.worker.terminate();
  }
}

export interface PoolOptions {
  /** Number of workers (default: hardwareConcurrency or 4). */
  size?: number;
  /** Factory to create a worker; defaults to `./worker.js` via import.meta.url. */
  workerFactory?: () => Worker;
}

function defaultWorkerFactory(): Worker {
  return new Worker(new URL("./worker.js", import.meta.url), { type: "module" });
}

/** A standalone ArrayBuffer holding exactly the bytes of `src` (safe to transfer). */
function freshCopy(src: ArrayBuffer | Uint8Array): ArrayBuffer {
  const view = src instanceof Uint8Array ? src : new Uint8Array(src);
  const out = new Uint8Array(view.byteLength);
  out.set(view);
  return out.buffer;
}

/** An opened file, decodable across the pool's workers. */
export class PooledGeoTIFFImage {
  constructor(
    private readonly pool: GeoTIFFWorkerPool,
    private readonly handles: number[],
    private readonly index: number,
    readonly meta: ImageMeta,
  ) {}

  getWidth(): number {
    return this.meta.width;
  }
  getHeight(): number {
    return this.meta.height;
  }
  getSamplesPerPixel(): number {
    return this.meta.samples;
  }

  async readRasters(
    opts: { window?: [number, number, number, number]; interleave?: boolean } = {},
  ): Promise<ReadRastersResult> {
    const w = this.pool.leastBusy();
    return this.pool.connections[w].readRasters(this.handles[w], this.index, opts);
  }
}

export class PooledGeoTIFF {
  constructor(
    private readonly pool: GeoTIFFWorkerPool,
    /** Per-worker handle for this file. */
    readonly handles: number[],
  ) {}

  async getImage(index = 0): Promise<PooledGeoTIFFImage> {
    const w = this.pool.leastBusy();
    const meta = await this.pool.connections[w].meta(this.handles[w], index);
    return new PooledGeoTIFFImage(this.pool, this.handles, index, meta);
  }

  async close(): Promise<void> {
    await Promise.all(this.pool.connections.map((c, w) => c.close(this.handles[w])));
  }
}

export class GeoTIFFWorkerPool {
  /** @internal */ connections: WorkerConnection[] = [];

  private constructor() {}

  static async create(
    wasmBytes?: ArrayBuffer | Uint8Array,
    options: PoolOptions = {},
  ): Promise<GeoTIFFWorkerPool> {
    const pool = new GeoTIFFWorkerPool();
    const size =
      options.size ??
      (typeof navigator !== "undefined" && navigator.hardwareConcurrency
        ? navigator.hardwareConcurrency
        : 4);
    const factory = options.workerFactory ?? defaultWorkerFactory;

    for (let i = 0; i < size; i++) {
      pool.connections.push(new WorkerConnection(factory()));
    }
    // When no bytes are supplied, workers use their embedded WASM. Otherwise
    // each worker needs its own standalone copy of the WASM bytes.
    await Promise.all(
      pool.connections.map((c) => c.init(wasmBytes ? freshCopy(wasmBytes) : undefined)),
    );
    return pool;
  }

  /** @internal index of the worker with the fewest in-flight decodes. */
  leastBusy(): number {
    let best = 0;
    for (let i = 1; i < this.connections.length; i++) {
      if (this.connections[i].inflight < this.connections[best].inflight) best = i;
    }
    return best;
  }

  /** Open a file on every worker (each gets its own copy + handle). */
  async fromArrayBuffer(buffer: ArrayBuffer | Uint8Array): Promise<PooledGeoTIFF> {
    const handles = await Promise.all(
      this.connections.map((c) => c.open(freshCopy(buffer))),
    );
    return new PooledGeoTIFF(this, handles);
  }

  destroy(): void {
    for (const c of this.connections) c.terminate();
    this.connections = [];
  }
}

export type { TypedArray, DType };
