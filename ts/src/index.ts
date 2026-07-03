/**
 * Package entry point for ztiff.
 *
 * Re-exports the high-level geotiff.js-compatible API plus the lower-level
 * `WasmRunner`. The caller supplies the WASM bytes to `WasmRunner.init`,
 * keeping this module free of runtime-specific fetch/file logic.
 */

export { WasmRunner } from "./runner";
export type { RasterResult, TypedArray, DType, RangeFetcher } from "./runner";
export {
  ZigGeoTIFF,
  ZigGeoTIFFImage,
  fromArrayBuffer,
  fromSource,
  fromUrl,
  fromBlob,
} from "./core";
export type {
  ReadRastersOptions,
  ReadRastersResult,
  InterleavedResult,
} from "./core";

export {
  TiffWorkerPool,
  PooledGeoTIFF,
  PooledGeoTIFFImage,
} from "./workerClient";
export type { PoolOptions, ImageMeta } from "./workerClient";
