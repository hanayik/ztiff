/**
 * Mask overlay support for the demo viewer.
 *
 * A mask is a single-channel binary TIFF pyramid that mirrors the base image's
 * level geometry (see tests/scripts/make_mask.py). We decode a whole pyramid
 * level through the zig-geotiff WASM engine and composite it onto a transparent
 * overlay canvas layered above the image canvas: foreground (>=128) is painted
 * as a translucent tint, background stays fully transparent.
 *
 * Two masks ship with the demo so you can compare codecs on identical geometry:
 *   - RLE  (PackBits): lossless, razor-sharp square edges.
 *   - JPEG (baseline): lossy, obvious ringing / mosquito noise along the edges.
 */

import { ZigGeoTiffEngine, type LevelInfo } from "./engines";

export type MaskId = "none" | "rle" | "jpeg";

export interface MaskChoice {
  id: MaskId;
  label: string;
  url: string;
}

export const MASKS: MaskChoice[] = [
  { id: "none", label: "None", url: "" },
  { id: "rle", label: "RLE / PackBits (lossless)", url: "/mask_rle.tif" },
  { id: "jpeg", label: "JPEG (lossy — artifacts)", url: "/mask_jpeg.tif" },
];

/** Jet colormap: map the mask sample value (0..255) to a distinct colour so
 *  lossy ringing / mosquito noise reads as a rainbow of values (blue = low,
 *  red = high) rather than a faint tint. Any foreground pixel (v > 0) is drawn
 *  at the caller's opacity; background (v == 0) stays fully transparent. */
function jet(t: number): [number, number, number] {
  const clamp = (x: number) => Math.max(0, Math.min(1, x));
  const r = clamp(1.5 - Math.abs(4 * t - 3));
  const g = clamp(1.5 - Math.abs(4 * t - 2));
  const b = clamp(1.5 - Math.abs(4 * t - 1));
  return [Math.round(r * 255), Math.round(g * 255), Math.round(b * 255)];
}

/** Precomputed 256-entry Jet LUT (RGB triplets). */
const JET_LUT: [number, number, number][] = Array.from({ length: 256 }, (_, i) => jet(i / 255));

export interface LoadedMask {
  id: MaskId;
  engine: ZigGeoTiffEngine;
  levels: LevelInfo[];
}

/** Fetch + open a mask by URL through a fresh zig-geotiff engine. */
export async function loadMask(id: MaskId, url: string): Promise<LoadedMask> {
  const resp = await fetch(url);
  const buf = await resp.arrayBuffer();
  const engine = new ZigGeoTiffEngine();
  const levels = await engine.open({ kind: "bytes", bytes: buf });
  return { id, engine, levels };
}

/** Clear an overlay canvas (mask "none" or toggled off). */
export function clearOverlay(canvas: HTMLCanvasElement | null): void {
  if (!canvas) return;
  const ctx = canvas.getContext("2d");
  if (ctx) ctx.clearRect(0, 0, canvas.width, canvas.height);
}

/**
 * Decode `level` of `mask` in full and composite it as a translucent tint onto
 * `canvas`. The canvas is sized to the level so it registers 1:1 with the base
 * image canvas (both scaled identically by CSS `object-fit: contain`).
 */
export async function drawMaskOverlay(
  canvas: HTMLCanvasElement | null,
  mask: LoadedMask,
  level: number,
  opacity: number,
): Promise<void> {
  if (!canvas) return;
  const info = mask.levels[level];
  if (!info) return;

  const { width, height } = info;
  const tile = await mask.engine.readTile(level, [0, 0, width, height]);
  const { data, samples } = tile;

  const alpha = Math.max(0, Math.min(1, opacity)) * 255;
  const rgba = new Uint8ClampedArray(width * height * 4);
  for (let i = 0, p = 0; i < width * height; i++, p += 4) {
    const v = data[i * samples];
    if (v > 0) {
      const [r, g, b] = JET_LUT[v];
      rgba[p] = r;
      rgba[p + 1] = g;
      rgba[p + 2] = b;
      rgba[p + 3] = alpha;
    }
    // else: leave fully transparent.
  }

  canvas.width = width;
  canvas.height = height;
  const ctx = canvas.getContext("2d")!;
  ctx.putImageData(new ImageData(rgba, width, height), 0, 0);
}
