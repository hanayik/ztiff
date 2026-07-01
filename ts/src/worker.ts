/**
 * Web Worker entry point for zig-geotiff.
 *
 * Runs the WASM decoder off the main thread. The client (`workerClient.ts`)
 * sends commands; results (decoded raster buffers) are returned as transferable
 * `ArrayBuffer`s for zero-copy hand-off back to the main thread.
 *
 * This module is runtime-agnostic: it uses the global `self`/`postMessage`
 * Worker API available in browsers, Bun and Node worker threads.
 */

import { WasmRunner, type RasterResult, type RangeFetcher } from "./runner";

let runner: WasmRunner | null = null;

// Per-handle range fetcher for streaming handles (absent for in-memory ones).
const fetchers = new Map<number, RangeFetcher>();
// Streaming handles whose bytes come from the main thread's shared cache (the
// worker-pool model); their staged chunks are dropped after each read.
const bridged = new Set<number>();
// Serializes reads on this worker's single WASM instance (its result state is
// global); cross-worker parallelism is unaffected since each worker has its
// own chain.
let readChain: Promise<void> = Promise.resolve();

// --- Main-thread fetch bridge (shared-cache pool mode) ----------------------
// The worker asks the main thread for byte ranges so the pool can serve them
// from one shared coalescing+LRU cache (mirroring geotiff.js's Pool). Each
// request is matched to its response by `reqId`.
let fetchReqId = 1;
const fetchPending = new Map<
  number,
  { resolve: (b: Uint8Array) => void; reject: (e: Error) => void }
>();

function bridgeFetcher(streamId: number): RangeFetcher {
  return (offset, length) =>
    new Promise<Uint8Array>((resolve, reject) => {
      const reqId = fetchReqId++;
      fetchPending.set(reqId, { resolve, reject });
      post({ type: "fetch", reqId, streamId, offset, length });
    });
}

/** A Range-request fetcher bound to `url`, run from inside the worker. */
function makeFetcher(url: string): RangeFetcher {
  return async (offset, length) => {
    const res = await fetch(url, {
      headers: { Range: `bytes=${offset}-${offset + length - 1}` },
    });
    if (!res.ok && res.status !== 206) {
      throw new Error(`range fetch failed: ${res.status}`);
    }
    return new Uint8Array(await res.arrayBuffer());
  };
}

type Req =
  | { type: "init"; id: number; wasm?: ArrayBuffer }
  | { type: "open"; id: number; bytes: ArrayBuffer }
  | { type: "openStream"; id: number; url?: string; fileSize: number; streamId?: number }
  | { type: "meta"; id: number; handle: number; index: number }
  | {
      type: "readRasters";
      id: number;
      handle: number;
      index: number;
      window?: [number, number, number, number];
      interleave?: boolean;
    }
  | {
      type: "readRGB";
      id: number;
      handle: number;
      index: number;
      window?: [number, number, number, number];
    }
  | { type: "close"; id: number; handle: number };

interface SerializedRaster {
  width: number;
  height: number;
  samples: number;
  interleaved: boolean;
  dtypes: string[];
  buffers: ArrayBuffer[];
}

function serialize(r: RasterResult): { payload: SerializedRaster; transfer: ArrayBuffer[] } {
  const buffers: ArrayBuffer[] = [];
  const dtypes: string[] = [];
  for (const arr of r.data) {
    // `arr` is a copied typed array (own buffer); transfer it.
    const buf = arr.buffer as ArrayBuffer;
    buffers.push(buf);
    dtypes.push(arr.constructor.name);
  }
  return {
    payload: {
      width: r.width,
      height: r.height,
      samples: r.samples,
      interleaved: r.interleaved,
      dtypes,
      buffers,
    },
    transfer: buffers,
  };
}

function post(message: unknown, transfer: Transferable[] = []): void {
  // `self` is the worker global scope.
  (self as unknown as Worker).postMessage(message, transfer);
}

self.onmessage = async (ev: MessageEvent<Req>) => {
  const msg = ev.data;
  // Fetch-bridge responses from the main thread (not a command; no `id`).
  const anyMsg = msg as unknown as {
    type?: string;
    reqId?: number;
    bytes?: ArrayBuffer;
    error?: string;
  };
  if (anyMsg.type === "fetchResult") {
    const p = fetchPending.get(anyMsg.reqId!);
    if (p) {
      fetchPending.delete(anyMsg.reqId!);
      if (anyMsg.error) p.reject(new Error(anyMsg.error));
      else p.resolve(new Uint8Array(anyMsg.bytes!));
    }
    return;
  }
  try {
    switch (msg.type) {
      case "init": {
        // Omit `wasm` to use the WASM embedded in the bundle.
        runner = await WasmRunner.init(msg.wasm);
        post({ id: msg.id, ok: true });
        break;
      }
      case "open": {
        if (!runner) throw new Error("worker not initialized");
        const handle = runner.open(new Uint8Array(msg.bytes));
        post({ id: msg.id, ok: true, handle });
        break;
      }
      case "openStream": {
        if (!runner) throw new Error("worker not initialized");
        // With a URL the worker fetches directly; otherwise it pulls bytes from
        // the main thread's shared cache (pool mode), tagged by streamId.
        const fetcher = msg.url ? makeFetcher(msg.url) : bridgeFetcher(msg.streamId ?? 0);
        const handle = await runner.openStream(msg.fileSize, fetcher);
        fetchers.set(handle, fetcher);
        if (!msg.url) bridged.add(handle);
        post({ id: msg.id, ok: true, handle });
        break;
      }
      case "meta": {
        if (!runner) throw new Error("worker not initialized");
        const { handle, index } = msg;
        post({
          id: msg.id,
          ok: true,
          meta: {
            width: runner.width(handle, index),
            height: runner.height(handle, index),
            samples: runner.samples(handle, index),
            tiled: runner.isTiled(handle, index),
            planarConfiguration: runner.planarConfiguration(handle, index),
            compression: runner.compression(handle, index),
            predictor: runner.predictor(handle, index),
            photometric: runner.photometric(handle, index),
            bitsPerSample: runner.bitsPerSample(handle, index, 0),
            sampleFormat: runner.sampleFormat(handle, index, 0),
            boundingBox: runner.boundingBox(handle, index),
            resolution: runner.resolution(handle, index),
            origin: runner.origin(handle, index),
          },
        });
        break;
      }
      case "readRasters": {
        if (!runner) throw new Error("worker not initialized");
        const fetcher = fetchers.get(msg.handle);
        // Run through the per-worker chain so only one read touches the WASM
        // instance (and its global result state) at a time.
        const doRead = (): Promise<RasterResult> =>
          fetcher
            ? runner!.readRastersStream(msg.handle, msg.index, fetcher, {
                window: msg.window,
                interleave: msg.interleave,
              })
            : Promise.resolve(
                runner!.readRasters(msg.handle, msg.index, {
                  window: msg.window,
                  interleave: msg.interleave,
                }),
              );
        const p = readChain.then(doRead, doRead).then((res) => {
          // Shared-cache mode: drop this read's tiles; the main-thread cache
          // keeps the working set, so worker memory stays bounded.
          if (bridged.has(msg.handle)) runner!.resetStream(msg.handle);
          return res;
        });
        readChain = p.then(
          () => undefined,
          () => undefined,
        );
        const res = await p;
        const { payload, transfer } = serialize(res);
        post({ id: msg.id, ok: true, raster: payload }, transfer);
        break;
      }
      case "readRGB": {
        if (!runner) throw new Error("worker not initialized");
        const fetcher = fetchers.get(msg.handle);
        const doRead = (): Promise<RasterResult> =>
          fetcher
            ? runner!.readRGBStream(msg.handle, msg.index, fetcher, { window: msg.window })
            : Promise.resolve(runner!.readRGB(msg.handle, msg.index, { window: msg.window }));
        const p = readChain.then(doRead, doRead).then((res) => {
          if (bridged.has(msg.handle)) runner!.resetStream(msg.handle);
          return res;
        });
        readChain = p.then(
          () => undefined,
          () => undefined,
        );
        const res = await p;
        const { payload, transfer } = serialize(res);
        post({ id: msg.id, ok: true, raster: payload }, transfer);
        break;
      }
      case "close": {
        runner?.close(msg.handle);
        fetchers.delete(msg.handle);
        bridged.delete(msg.handle);
        post({ id: msg.id, ok: true });
        break;
      }
    }
  } catch (err) {
    post({ id: msg.id, ok: false, error: (err as Error).message });
  }
};
