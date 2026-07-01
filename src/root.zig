//! zig-geotiff: a pure-Zig port of geotiff.js (the reading path).
//!
//! Public surface mirrors geotiff.js where practical:
//!   * `GeoTIFF.fromBytes` ~ `fromArrayBuffer`
//!   * `GeoTIFF.getImage` / `imageCount`
//!   * `Image.readRasters` ~ `GeoTIFFImage.readRasters`
//!   * geo helpers `getOrigin` / `getResolution` / `getBoundingBox`
//!   * RGB conversions in `rgb`
//!
//! The native CLI (`main.zig`) and the WASM reactor (`wasm.zig`) are thin
//! shells over this module.

const std = @import("std");

pub const globals = @import("globals.zig");
pub const reader = @import("reader.zig");
pub const source = @import("source.zig");
pub const ifd = @import("ifd.zig");
pub const compression = @import("compression.zig");
pub const inflate = @import("inflate.zig");
pub const jpeg = @import("jpeg.zig");
pub const predictor = @import("predictor.zig");
pub const typedarray = @import("typedarray.zig");
pub const image = @import("image.zig");
pub const rgb = @import("rgb.zig");

const tiff = @import("tiff.zig");

pub const GeoTIFF = tiff.GeoTIFF;
pub const getOrigin = tiff.getOrigin;
pub const getResolution = tiff.getResolution;
pub const getBoundingBox = tiff.getBoundingBox;
pub const getTiePoints = tiff.getTiePoints;
pub const TiePoint = tiff.TiePoint;

pub const Image = image.Image;
pub const Raster = image.Raster;
pub const RGB = image.RGB;
pub const ReadOptions = image.ReadOptions;
pub const TypedArray = typedarray.TypedArray;
pub const Source = source.Source;
pub const MemorySource = source.MemorySource;
pub const SliceStore = source.SliceStore;

/// Native, synchronous file-backed source (positioned reads). Not usable on
/// `wasm32-freestanding` (no filesystem); the WASM host streams via `SliceStore`.
pub const FileSource = @import("filesource.zig").FileSource;

test {
    // Pull in the inline tests of every module.
    _ = globals;
    _ = reader;
    _ = source;
    _ = ifd;
    _ = compression;
    _ = inflate;
    _ = jpeg;
    _ = predictor;
    _ = typedarray;
    _ = image;
    _ = rgb;
    _ = tiff;
}
