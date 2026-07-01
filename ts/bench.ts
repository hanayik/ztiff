import { readFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { inflate } from "pako";
import { fromArrayBuffer as refFromArrayBuffer } from "geotiff";
import { WasmRunner } from "./src/runner";
import { fromArrayBuffer as zigFromArrayBuffer } from "./src/core";

const HERE = dirname(fileURLToPath(import.meta.url));
const FIX = join(HERE, "..", "tests", "fixtures");
const runner = WasmRunner.initSync(readFileSync(join(HERE, "src", "geotiff.wasm")));

const name = process.argv[2] ?? "deflate.tiff";
const bytes = readFileSync(join(FIX, name));
const ab = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;

const N = Number(process.argv[3] ?? 20);

async function timeZig() {
  const zig = await zigFromArrayBuffer(bytes, runner);
  const img = await zig.getImage();
  const t0 = performance.now();
  for (let i = 0; i < N; i++) await img.readRasters();
  const dt = performance.now() - t0;
  zig.close();
  return dt / N;
}
async function timeRef() {
  const ref = await refFromArrayBuffer(ab);
  const img = await ref.getImage();
  const t0 = performance.now();
  for (let i = 0; i < N; i++) await img.readRasters();
  const dt = performance.now() - t0;
  return dt / N;
}

const z = await timeZig();
const r = await timeRef();
console.log(`${name}: zig ${z.toFixed(2)}ms  ref(pako) ${r.toFixed(2)}ms  ratio ${(z / r).toFixed(2)}x`);
