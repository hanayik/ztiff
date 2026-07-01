#!/usr/bin/env python3
"""Regenerate the geotiff.js test-data variants with tifffile.

The reference `test/data/setup_data.sh` uses GDAL/ImageMagick (unavailable
here). We instead read the two base rasters that the script downloads
(`initial.tiff`, `rgb.tiff`) and re-encode the same pixel data into the same
set of variants using tifffile + imagecodecs. The exact byte layout differs
from GDAL's, but every variant exercises the same decode path, and the
differential harness compares our Zig decoder against the reference geotiff.js
decoder on these *identical* files — so conformance is still well-defined.

Run via the throwaway venv created in /tmp/gtenv.
"""
import os
import sys
import numpy as np
import tifffile

HERE = os.path.dirname(os.path.abspath(__file__))
FIX = os.path.normpath(os.path.join(HERE, "..", "fixtures"))


def load(name):
    return tifffile.imread(os.path.join(FIX, name))


def write(name, data, **kw):
    path = os.path.join(FIX, name)
    tifffile.imwrite(path, data, **kw)
    print(f"  wrote {name:36s} shape={data.shape} dtype={data.dtype}")


def main():
    initial = load("initial.tiff")   # (448, 539, 15) uint16 (samples last)
    rgb = load("rgb.tiff")           # (449, 541, 3) uint8
    print(f"initial {initial.shape} {initial.dtype};  rgb {rgb.shape} {rgb.dtype}")

    # --- single-band variants derived from the first band of `initial` -------
    band = initial[..., 0].copy()    # (448, 539) uint16

    # multi-sample base, contig (planar=1) and separate (planar=2)
    write("stripped.tiff", initial, photometric="minisblack", planarconfig="contig", rowsperstrip=8)
    write("tiled.tiff", initial, photometric="minisblack", tile=(32, 32))
    write("interleave.tiff", initial, photometric="minisblack", planarconfig="separate", rowsperstrip=8)
    write("tiledplanar.tiff", initial, photometric="minisblack", planarconfig="separate", tile=(32, 32))
    write("tiledplanarlzw.tiff", initial, photometric="minisblack", planarconfig="separate",
          tile=(32, 32), compression="lzw")

    # dtype conversions (single band keeps files small)
    write("int32.tiff", band.astype(np.int32), photometric="minisblack", rowsperstrip=8)
    write("uint32.tiff", band.astype(np.uint32), photometric="minisblack", rowsperstrip=8)
    write("float32.tiff", band.astype(np.float32), photometric="minisblack", rowsperstrip=8)
    write("float64.tiff", band.astype(np.float64), photometric="minisblack", rowsperstrip=8)

    # compression variants on the multi-sample base
    write("lzw.tiff", initial, photometric="minisblack", planarconfig="contig", compression="lzw", rowsperstrip=8)
    write("deflate.tiff", initial, photometric="minisblack", planarconfig="contig", compression="deflate", rowsperstrip=8)
    write("deflate_predictor.tiff", initial, photometric="minisblack", planarconfig="contig", compression="deflate",
          predictor=True, rowsperstrip=8)
    write("deflate_predictor_big_strips.tiff", initial, photometric="minisblack", planarconfig="contig",
          compression="deflate", predictor=True, rowsperstrip=128)
    write("deflate_predictor_tiled.tiff", initial, photometric="minisblack",
          compression="deflate", predictor=True, tile=(32, 32))
    write("packbits.tiff", initial, photometric="minisblack", planarconfig="contig", compression="packbits", rowsperstrip=8)
    write("lzw_predictor.tiff", initial, photometric="minisblack", planarconfig="contig", compression="lzw",
          predictor=True, rowsperstrip=8)
    write("float64lzw.tiff", band.astype(np.float64), photometric="minisblack",
          compression="lzw", rowsperstrip=8)
    write("zstd.tiff", initial, photometric="minisblack", planarconfig="contig", compression="zstd", rowsperstrip=8)
    write("float32zstd.tiff", band.astype(np.float32), photometric="minisblack",
          compression="zstd", rowsperstrip=8)

    # bigtiff
    write("bigtiff.tiff", initial, photometric="minisblack", planarconfig="contig", bigtiff=True, rowsperstrip=8)

    # small (resampled) — nearest decimation by 10x
    small = initial[::10, ::10, :].copy()
    write("small.tiff", small, photometric="minisblack", planarconfig="contig", rowsperstrip=8)

    # --- color images --------------------------------------------------------
    write("rgb_stripped.tiff", rgb, photometric="rgb", planarconfig="contig", rowsperstrip=8)
    write("rgb_tiled.tiff", rgb, photometric="rgb", tile=(32, 32))
    write("rgb_deflate.tiff", rgb, photometric="rgb", compression="deflate", rowsperstrip=8)
    write("rgb_lzw.tiff", rgb, photometric="rgb", compression="lzw", rowsperstrip=8)

    print("done.")


if __name__ == "__main__":
    main()
