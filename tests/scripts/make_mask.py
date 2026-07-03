#!/usr/bin/env python3
"""Generate binary mask pyramids that mirror web/public/pyramid.tif.

Two outputs, identical geometry (same IFD chain / level dimensions as the base
image), single-channel 8-bit, a centred filled square (0 = background,
255 = foreground):

  mask_rle.tif   - PackBits (RLE) compression: lossless, exact edges.
  mask_jpeg.tif  - baseline JPEG compression: lossy, visible ringing artifacts
                   along the square's edges (the whole point of the demo).

Both are written as a multi-IFD "pyramid" (one top-level directory per level),
matching how pyramid.tif was produced by tifffile so getImage(i) lines up.
"""

import json
import numpy as np
import tifffile

BASE = "../../web/public/pyramid.tif"
OUT_RLE = "../../web/public/mask_rle.tif"
OUT_JPEG = "../../web/public/mask_jpeg.tif"

# Fraction of the (square) level that the centred foreground square covers.
SQUARE_FRAC = 0.5

# Nudge the square off the JPEG 8x8 block grid so the lossy version rings
# visibly along every edge (edges landing exactly on block boundaries barely
# ring, which would defeat the demo).
EDGE_OFFSET = 3

# Baseline JPEG quality for the lossy mask. Low enough that the ringing /
# mosquito-noise around the square's edges is obvious at 1:1.
JPEG_QUALITY = 30


def level_dims(path):
    """Return [(w, h), ...] for every top-level IFD in the base pyramid."""
    dims = []
    with tifffile.TiffFile(path) as tif:
        for page in tif.pages:
            dims.append((page.imagewidth, page.imagelength))
    return dims


def make_level(w, h):
    """A centred filled square: 255 inside, 0 outside (uint8, shape (h, w))."""
    m = np.zeros((h, w), dtype=np.uint8)
    sw = int(round(w * SQUARE_FRAC))
    sh = int(round(h * SQUARE_FRAC))
    x0 = (w - sw) // 2 + EDGE_OFFSET
    y0 = (h - sh) // 2 + EDGE_OFFSET
    m[y0 : y0 + sh, x0 : x0 + sw] = 255
    return m


def write_pyramid(path, dims, compression, **extra):
    """Write one IFD per level, largest first, as a flat directory chain."""
    with tifffile.TiffWriter(path, bigtiff=False) as tw:
        for i, (w, h) in enumerate(dims):
            data = make_level(w, h)
            desc = json.dumps({"shape": [h, w], "mask": True, "level": i})
            tw.write(
                data,
                photometric="minisblack",
                compression=compression,
                metadata=None,
                description=desc,
                **extra,
            )


def main():
    dims = level_dims(BASE)
    print("base pyramid levels:", dims)

    # PackBits == TIFF run-length encoding, lossless.
    write_pyramid(OUT_RLE, dims, compression="packbits")
    print("wrote", OUT_RLE)

    # Baseline JPEG, quality low enough to make the ringing obvious in the demo.
    write_pyramid(
        OUT_JPEG, dims, compression="jpeg", compressionargs={"level": JPEG_QUALITY}
    )
    print("wrote", OUT_JPEG)


if __name__ == "__main__":
    main()
