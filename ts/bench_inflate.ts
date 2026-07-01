import { readFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { inflate } from "pako";
import { fromArrayBuffer as refFromArrayBuffer } from "geotiff";
import { WasmRunner } from "./src/runner";

const HERE = dirname(fileURLToPath(import.meta.url));
const FIX = join(HERE, "..", "tests", "fixtures");
const runner = WasmRunner.initSync(readFileSync(join(HERE, "src", "geotiff.wasm"))) as any;
const e = (runner as any).exports;

const name = process.argv[2] ?? "deflate.tiff";
const N = Number(process.argv[3] ?? 200);
const bytes = readFileSync(join(FIX, name));
const ab = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;

const ref = await refFromArrayBuffer(ab);
const img = await ref.getImage();
const fd: any = (img as any).fileDirectory;
const offs: number[] = Array.from(fd.StripOffsets ?? fd.TileOffsets);
const counts: number[] = Array.from(fd.StripByteCounts ?? fd.TileByteCounts);

// pick the largest block
let bi = 0;
for (let i = 1; i < counts.length; i++) if (counts[i] > counts[bi]) bi = i;
const comp = bytes.subarray(offs[bi], offs[bi] + counts[bi]);
console.log(`${name}: block ${bi} compressed=${comp.length}B blocks=${counts.length}`);

// warm-up + expected size
const dec = inflate(comp);
const expected = dec.length;

// pako timing
{
  const t0 = performance.now();
  for (let i = 0; i < N; i++) inflate(comp);
  const dt = (performance.now() - t0) / N;
  var pakoMs = dt;
}

// zig wasm timing
{
  const ptr = e.gt_alloc(comp.length) >>> 0;
  new Uint8Array(e.memory.buffer, ptr, comp.length).set(comp);
  // correctness check
  const n = e.gt_bench_inflate(ptr, comp.length, expected);
  if (n !== expected) throw new Error(`zig inflate len ${n} != ${expected}`);
  const rp = e.gt_bench_ptr() >>> 0;
  const got = new Uint8Array(e.memory.buffer, rp, n);
  for (let i = 0; i < n; i++) if (got[i] !== dec[i]) throw new Error(`mismatch at ${i}`);

  const t0 = performance.now();
  for (let i = 0; i < N; i++) e.gt_bench_inflate(ptr, comp.length, expected);
  const dt = (performance.now() - t0) / N;
  var zigMs = dt;
  e.gt_free(ptr, comp.length);
}

const mbps = (ms: number) => (expected / 1e6 / (ms / 1000)).toFixed(0);
console.log(
  `  inflate ${expected}B: zig ${zigMs!.toFixed(3)}ms (${mbps(zigMs!)}MB/s)  pako ${pakoMs!.toFixed(3)}ms (${mbps(pakoMs!)}MB/s)  ratio ${(zigMs! / pakoMs!).toFixed(2)}x`,
);
