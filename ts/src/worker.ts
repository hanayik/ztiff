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

import { WasmRunner, type RasterResult } from "./runner";

let runner: WasmRunner | null = null;

type Req =
  | { type: "init"; id: number; wasm?: ArrayBuffer }
  | { type: "open"; id: number; bytes: ArrayBuffer }
  | { type: "meta"; id: number; handle: number; index: number }
  | {
      type: "readRasters";
      id: number;
      handle: number;
      index: number;
      window?: [number, number, number, number];
      interleave?: boolean;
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
        const res = runner.readRasters(msg.handle, msg.index, {
          window: msg.window,
          interleave: msg.interleave,
        });
        const { payload, transfer } = serialize(res);
        post({ id: msg.id, ok: true, raster: payload }, transfer);
        break;
      }
      case "close": {
        runner?.close(msg.handle);
        post({ id: msg.id, ok: true });
        break;
      }
    }
  } catch (err) {
    post({ id: msg.id, ok: false, error: (err as Error).message });
  }
};
