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

import type { TypedArray, DType, RangeFetcher } from "./runner";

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

/**
 * A shared, main-thread block cache over a `RangeFetcher` (mirrors geotiff.js's
 * BlockedSource). Reads are served from fixed-size blocks; missing contiguous
 * blocks are coalesced into one fetch, concurrent requests for the same block
 * are deduplicated, and least-recently-used blocks are evicted past `maxBytes`.
 * One instance is shared by all pool workers, so a byte range fetched for one
 * worker is reused by every other worker.
 */
export class BlockCache {
  private readonly blocks = new Map<number, Uint8Array>();
  private readonly lru: number[] = []; // block ids, most-recently-used last
  private readonly inflight = new Map<number, Promise<void>>();
  private bytes = 0;

  constructor(
    private readonly fetcher: RangeFetcher,
    private readonly fileSize: number,
    private readonly blockSize = 512 * 1024,
    private readonly maxBytes = 256 * 1024 * 1024,
  ) {}

  async read(offset: number, length: number): Promise<Uint8Array> {
    const end = Math.min(offset + length, this.fileSize);
    const b0 = Math.floor(offset / this.blockSize);
    const b1 = Math.floor((end - 1) / this.blockSize);
    await this.ensure(b0, b1);
    const out = new Uint8Array(length);
    for (let b = b0; b <= b1; b++) {
      const blk = this.blocks.get(b);
      if (!blk) continue;
      this.touch(b);
      const blkStart = b * this.blockSize;
      const s = Math.max(offset, blkStart);
      const e = Math.min(end, blkStart + blk.length);
      if (e > s) out.set(blk.subarray(s - blkStart, e - blkStart), s - offset);
    }
    return out;
  }

  /** Ensure blocks [b0, b1] are resident, coalescing contiguous misses. */
  private async ensure(b0: number, b1: number): Promise<void> {
    const jobs: Promise<void>[] = [];
    let run: number[] = [];
    const flush = () => {
      if (run.length) {
        jobs.push(this.fetchRun(run[0], run[run.length - 1]));
        run = [];
      }
    };
    for (let b = b0; b <= b1; b++) {
      if (this.blocks.has(b)) {
        flush();
        continue;
      }
      const pend = this.inflight.get(b);
      if (pend) {
        flush();
        jobs.push(pend);
        continue;
      }
      run.push(b);
    }
    flush();
    await Promise.all(jobs);
  }

  private fetchRun(bStart: number, bEnd: number): Promise<void> {
    const offset = bStart * this.blockSize;
    const end = Math.min((bEnd + 1) * this.blockSize, this.fileSize);
    const p = (async () => {
      const data = await this.fetcher(offset, end - offset);
      for (let b = bStart; b <= bEnd; b++) {
        const s = (b - bStart) * this.blockSize;
        if (s >= data.length) break;
        const e = Math.min(s + this.blockSize, data.length);
        if (!this.blocks.has(b)) {
          const blk = data.subarray(s, e);
          this.blocks.set(b, blk);
          this.bytes += blk.length;
          this.touch(b);
        }
      }
      this.evict();
    })();
    for (let b = bStart; b <= bEnd; b++) this.inflight.set(b, p);
    void p.finally(() => {
      for (let b = bStart; b <= bEnd; b++) if (this.inflight.get(b) === p) this.inflight.delete(b);
    });
    return p;
  }

  private touch(b: number): void {
    const i = this.lru.indexOf(b);
    if (i >= 0) this.lru.splice(i, 1);
    this.lru.push(b);
  }

  private evict(): void {
    while (this.bytes > this.maxBytes && this.lru.length > 1) {
      const b = this.lru.shift()!;
      const blk = this.blocks.get(b);
      if (blk) {
        this.bytes -= blk.length;
        this.blocks.delete(b);
      }
    }
  }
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
  /** Byte-range sources for streaming handles, keyed by streamId (pool mode). */
  private readonly fetchSources = new Map<number, (offset: number, length: number) => Promise<Uint8Array>>();

  constructor(private readonly worker: Worker) {
    this.worker.onmessage = (ev: MessageEvent) => {
      const data = ev.data;
      if (data && data.type === "fetch") {
        this.handleFetch(data.streamId, data.reqId, data.offset, data.length);
        return;
      }
      const { id, ok, error, ...rest } = data;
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

  setFetchSource(streamId: number, fn: (offset: number, length: number) => Promise<Uint8Array>): void {
    this.fetchSources.set(streamId, fn);
  }
  removeFetchSource(streamId: number): void {
    this.fetchSources.delete(streamId);
  }

  /** Answer a worker's byte-range request from the matching shared cache. */
  private handleFetch(streamId: number, reqId: number, offset: number, length: number): void {
    const src = this.fetchSources.get(streamId);
    if (!src) {
      this.worker.postMessage({ type: "fetchResult", reqId, error: "no fetch source" });
      return;
    }
    src(offset, length)
      .then((bytes) => {
        // `bytes` is a fresh buffer (from BlockCache.read); transfer it.
        const buf = bytes.buffer as ArrayBuffer;
        this.worker.postMessage({ type: "fetchResult", reqId, bytes: buf }, [buf]);
      })
      .catch((err) => {
        this.worker.postMessage({
          type: "fetchResult",
          reqId,
          error: String(err?.message ?? err),
        });
      });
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

  async openStream(url: string, fileSize: number): Promise<number> {
    const r = await this.send<{ handle: number }>({ type: "openStream", url, fileSize });
    return r.handle;
  }

  /** Open a streaming handle that pulls bytes from the main thread (via a
   * per-streamId fetch source). */
  async openStreamBridged(fileSize: number, streamId: number): Promise<number> {
    const r = await this.send<{ handle: number }>({ type: "openStream", fileSize, streamId });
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

  async readRGB(
    handle: number,
    index: number,
    opts: { window?: [number, number, number, number] },
  ): Promise<ReadRastersResult> {
    this.inflight++;
    try {
      const r = await this.send<{ raster: any }>({
        type: "readRGB",
        handle,
        index,
        window: opts.window,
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

  /** Display-ready interleaved RGB (Uint8, 3/pixel), photometric applied. */
  async readRGB(
    opts: { window?: [number, number, number, number] } = {},
  ): Promise<ReadRastersResult> {
    const w = this.pool.leastBusy();
    return this.pool.connections[w].readRGB(this.handles[w], this.index, opts);
  }
}

export class PooledGeoTIFF {
  constructor(
    private readonly pool: GeoTIFFWorkerPool,
    /** Per-worker handle for this file. */
    readonly handles: number[],
    /** Streaming cache id, when opened via `fromUrl` (else undefined). */
    private readonly streamId?: number,
  ) {}

  async getImage(index = 0): Promise<PooledGeoTIFFImage> {
    const w = this.pool.leastBusy();
    const meta = await this.pool.connections[w].meta(this.handles[w], index);
    return new PooledGeoTIFFImage(this.pool, this.handles, index, meta);
  }

  async close(): Promise<void> {
    await Promise.all(this.pool.connections.map((c, w) => c.close(this.handles[w])));
    if (this.streamId !== undefined) this.pool.releaseStream(this.streamId);
  }
}

export class GeoTIFFWorkerPool {
  /** @internal */ connections: WorkerConnection[] = [];
  /** @internal shared block caches for streaming reads, keyed by streamId. */
  private caches = new Map<number, BlockCache>();
  private nextStreamId = 1;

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

  /**
   * Open a file in *streaming* mode across the pool with a single shared
   * main-thread cache. Byte ranges are fetched once (coalesced + LRU-cached)
   * and served to whichever worker needs them, so there is no cross-worker
   * duplication and worker memory stays bounded (each worker drops its tiles
   * after every read). This mirrors geotiff.js's Pool. `fileSize` is taken
   * from a HEAD request when omitted.
   */
  async fromUrl(url: string, fileSize?: number): Promise<PooledGeoTIFF> {
    let size = fileSize;
    if (size === undefined) {
      const head = await fetch(url, { method: "HEAD" });
      size = Number(head.headers.get("content-length"));
      if (!Number.isFinite(size) || size <= 0) {
        throw new Error("could not determine file size (missing Content-Length)");
      }
    }
    // One shared cache over the network fetcher, feeding every worker.
    const fetcher: RangeFetcher = async (offset, length) => {
      const res = await fetch(url, {
        headers: { Range: `bytes=${offset}-${offset + length - 1}` },
      });
      if (!res.ok && res.status !== 206) throw new Error(`range fetch failed: ${res.status}`);
      return new Uint8Array(await res.arrayBuffer());
    };
    // One shared cache over the network fetcher, feeding every worker for this
    // file. Routed by a unique streamId so concurrent opens don't collide.
    const streamId = this.nextStreamId++;
    const cache = new BlockCache(fetcher, size);
    this.caches.set(streamId, cache);
    for (const c of this.connections) c.setFetchSource(streamId, (o, l) => cache.read(o, l));
    const handles = await Promise.all(
      this.connections.map((c) => c.openStreamBridged(size!, streamId)),
    );
    return new PooledGeoTIFF(this, handles, streamId);
  }

  /** @internal Release a streaming cache + its per-connection fetch sources. */
  releaseStream(streamId: number): void {
    this.caches.delete(streamId);
    for (const c of this.connections) c.removeFetchSource(streamId);
  }

  destroy(): void {
    for (const c of this.connections) c.terminate();
    this.connections = [];
    this.caches.clear();
  }
}

export type { TypedArray, DType };
