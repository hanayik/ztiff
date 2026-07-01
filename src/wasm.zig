//! WebAssembly reactor: a memory-staging API over the pure reader.
//!
//! The browser cannot hand a filesystem to WASM, so the caller stages the whole
//! file in linear memory and we parse it there. Decoded rasters live in a
//! per-result arena and are exposed zero-copy: the JS/TS wrapper builds typed
//! arrays directly over WASM memory using the returned pointer + dtype + length.
//!
//! Protocol:
//!   ptr   = gt_alloc(len)                       — scratch buffer to fill
//!   h     = gt_open(ptr, len)                   — parse; returns handle (>=0)
//!   ... query gt_width(h,i) / gt_bbox(h,i,out) / ...
//!   n     = gt_read_rasters(h, i, x0,y0,x1,y1, interleave)  — 0 on success
//!   ... read gt_result_* (width/height/samples/dtype/ptr/len)
//!   gt_close(h)                                 — release the file + metadata
//!
//! Passing x0==x1==y0==y1==-1 (i.e. window all -1) selects the whole image.

const std = @import("std");
const geotiff = @import("root.zig");

const allocator = std.heap.wasm_allocator;

/// A parsed file handle. Two modes share this slot type:
///   * in-memory  — `bytes` owns the whole file (staged by `gt_open`).
///   * streaming  — `store` owns a set of fetched ranges; the host adds chunks
///     and (re)parses / (re)reads until every needed range is present. See the
///     `gt_stream_*` protocol below.
const Handle = struct {
    tiff: ?geotiff.GeoTIFF = null,
    bytes: ?[]u8 = null,
    store: ?*geotiff.SliceStore = null,
    chunks: std.ArrayListUnmanaged([]u8) = .empty,
};

const max_handles = 64;
var handles: [max_handles]?Handle = .{null} ** max_handles;

const Result = struct {
    raster: geotiff.Raster,
};
var result: ?Result = null;

fn freeTypedArray(arr: geotiff.TypedArray) void {
    switch (arr) {
        inline else => |v| allocator.free(v),
    }
}

// --- Memory management -------------------------------------------------------

export fn gt_alloc(len: usize) ?[*]u8 {
    const buf = allocator.alloc(u8, len) catch return null;
    return buf.ptr;
}

export fn gt_free(ptr: [*]u8, len: usize) void {
    allocator.free(ptr[0..len]);
}

// --- Open / close ------------------------------------------------------------

/// Take ownership of `[ptr, ptr+len)` (must be from gt_alloc) and parse it.
/// Returns a handle index, or -1 on failure.
export fn gt_open(ptr: [*]u8, len: usize) i32 {
    const bytes = ptr[0..len];
    const tiff = geotiff.GeoTIFF.fromBytes(allocator, bytes) catch {
        allocator.free(bytes);
        return -1;
    };
    for (&handles, 0..) |*slot, i| {
        if (slot.* == null) {
            slot.* = .{ .tiff = tiff, .bytes = bytes };
            return @intCast(i);
        }
    }
    var t = tiff;
    t.deinit();
    allocator.free(bytes);
    return -1;
}

export fn gt_close(handle: i32) void {
    const h = handleAt(handle) orelse return;
    if (h.tiff) |*t| t.deinit();
    if (h.bytes) |b| allocator.free(b);
    for (h.chunks.items) |c| allocator.free(c);
    h.chunks.deinit(allocator);
    if (h.store) |s| {
        s.deinit(allocator);
        allocator.destroy(s);
    }
    handles[@intCast(handle)] = null;
}

fn handleAt(handle: i32) ?*Handle {
    if (handle < 0 or handle >= max_handles) return null;
    if (handles[@intCast(handle)]) |*h| return h;
    return null;
}

fn imageAt(handle: i32, index: i32) ?geotiff.Image {
    const h = handleAt(handle) orelse return null;
    var t = &(h.tiff orelse return null);
    return t.getImage(@intCast(index)) catch null;
}

// --- Streaming (range-fetch) protocol ---------------------------------------
//
// The browser cannot fetch synchronously, so parsing/reading drives the host:
//
//   h = gt_stream_open(fileSize)
//   loop:
//     code = gt_stream_parse(h)          // 0 ok, 1 need-more, <0 error
//     if code == 1:
//        off = gt_stream_needed_offset(h); len = gt_stream_needed_len(h)
//        ptr = gt_alloc(len); <JS fetches [off, off+len) and copies into ptr>
//        gt_stream_add_chunk(h, off, ptr, len)
//        continue
//   ... same need-more loop wraps gt_read_rasters (code -20 == need-more).
//
// `gt_tile_range` lets the host prefetch the exact bytes a read will touch and
// avoid the per-tile retry round-trips.

/// Result code for "a range must be fetched before this call can succeed".
const NEED_MORE: i32 = -20;

export fn gt_stream_open(file_size: f64) i32 {
    const store = allocator.create(geotiff.SliceStore) catch return -1;
    store.* = .{ .total_size = @intFromFloat(file_size) };
    for (&handles, 0..) |*slot, i| {
        if (slot.* == null) {
            slot.* = .{ .store = store };
            return @intCast(i);
        }
    }
    store.deinit(allocator);
    allocator.destroy(store);
    return -1;
}

/// Register a staged range: `[ptr, ptr+len)` holds file bytes at `offset`.
/// The handle takes ownership of `ptr` (must be from `gt_alloc`).
export fn gt_stream_add_chunk(handle: i32, offset: f64, ptr: [*]u8, len: usize) i32 {
    const h = handleAt(handle) orelse return -1;
    const store = h.store orelse return -1;
    const buf = ptr[0..len];
    h.chunks.append(allocator, buf) catch return -1;
    store.addChunk(allocator, @intFromFloat(offset), buf) catch return -1;
    return 0;
}

/// Attempt to parse metadata from the currently-staged chunks.
/// Returns 0 (done), 1 (need-more; query gt_stream_needed_*), or <0 (error).
export fn gt_stream_parse(handle: i32) i32 {
    const h = handleAt(handle) orelse return -1;
    const store = h.store orelse return -1;
    if (h.tiff != null) return 0; // already parsed
    const tiff = geotiff.GeoTIFF.fromSource(allocator, store.source()) catch |err| {
        return switch (err) {
            error.OutOfBounds => 1,
            error.OutOfMemory => -10,
            else => -2,
        };
    };
    h.tiff = tiff;
    return 0;
}

export fn gt_stream_needed_offset(handle: i32) f64 {
    const h = handleAt(handle) orelse return -1;
    const store = h.store orelse return -1;
    return @floatFromInt(store.needed_offset);
}

export fn gt_stream_needed_len(handle: i32) f64 {
    const h = handleAt(handle) orelse return -1;
    const store = h.store orelse return -1;
    return @floatFromInt(store.needed_len);
}

/// Free all staged tile chunks for a streaming handle, keeping parsed metadata.
/// A host with its own (shared) cache calls this after each read so a worker's
/// resident memory stays bounded to the current read's tiles. Returns 0 on ok.
export fn gt_stream_reset(handle: i32) i32 {
    const h = handleAt(handle) orelse return -1;
    const store = h.store orelse return -1;
    for (h.chunks.items) |c| allocator.free(c);
    h.chunks.clearRetainingCapacity();
    store.clear();
    return 0;
}

export fn gt_tile_width(handle: i32, index: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return @intCast(img.tileWidth());
}

export fn gt_tile_height(handle: i32, index: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return @intCast(img.tileHeight());
}

/// Write [offset, byteCount] (2 x f64) of the tile/strip backing grid cell
/// (x, y) for `sample`. `byteCount == 0` means a sparse block (no fetch
/// needed). Returns 0 on success.
export fn gt_tile_range(handle: i32, index: i32, x: i32, y: i32, sample: i32, out_ptr: [*]f64) i32 {
    const img = imageAt(handle, index) orelse return -1;
    const r = img.tileByteRange(@intCast(x), @intCast(y), @intCast(sample));
    out_ptr[0] = @floatFromInt(r.offset);
    out_ptr[1] = @floatFromInt(r.byte_count);
    return 0;
}

// --- Metadata queries --------------------------------------------------------

export fn gt_image_count(handle: i32) i32 {
    const h = handleAt(handle) orelse return -1;
    const t = &(h.tiff orelse return -1);
    return @intCast(t.imageCount());
}

export fn gt_width(handle: i32, index: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return @intCast(img.width());
}

export fn gt_height(handle: i32, index: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return @intCast(img.height());
}

export fn gt_samples(handle: i32, index: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return @intCast(img.samplesPerPixel());
}

export fn gt_tiled(handle: i32, index: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return if (img.isTiled()) 1 else 0;
}

export fn gt_planar(handle: i32, index: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return @intCast(img.planarConfiguration());
}

export fn gt_compression(handle: i32, index: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return @intCast(img.compressionId());
}

export fn gt_predictor(handle: i32, index: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return @intCast(img.predictorId());
}

export fn gt_photometric(handle: i32, index: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return if (img.photometric()) |p| @intCast(p) else -1;
}

export fn gt_bits_per_sample(handle: i32, index: i32, sample: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return @intCast(img.bitsPerSample(@intCast(sample)));
}

export fn gt_sample_format(handle: i32, index: i32, sample: i32) i32 {
    const img = imageAt(handle, index) orelse return -1;
    return @intCast(img.sampleFormat(@intCast(sample)));
}

/// Write [minX, minY, maxX, maxY] as 4 f64 into out_ptr. Returns 0 on success.
export fn gt_bbox(handle: i32, index: i32, out_ptr: [*]f64) i32 {
    const img = imageAt(handle, index) orelse return -1;
    const bbox = geotiff.getBoundingBox(img) catch return -2;
    @memcpy(out_ptr[0..4], &bbox);
    return 0;
}

/// Write [x, y, z] resolution as 3 f64 into out_ptr. Returns 0 on success.
export fn gt_resolution(handle: i32, index: i32, out_ptr: [*]f64) i32 {
    const img = imageAt(handle, index) orelse return -1;
    const res = geotiff.getResolution(img) catch return -2;
    @memcpy(out_ptr[0..3], &res);
    return 0;
}

/// Write [x, y, z] origin as 3 f64 into out_ptr. Returns 0 on success.
export fn gt_origin(handle: i32, index: i32, out_ptr: [*]f64) i32 {
    const img = imageAt(handle, index) orelse return -1;
    const o = geotiff.getOrigin(img) catch return -2;
    @memcpy(out_ptr[0..3], &o);
    return 0;
}

// --- Raster reading ----------------------------------------------------------

fn clearResult() void {
    if (result) |*r| {
        for (r.raster.data) |arr| freeTypedArray(arr);
        allocator.free(r.raster.data);
        result = null;
    }
}

/// Read rasters from image `index`. The window (x0,y0,x1,y1) selects a pixel
/// sub-rectangle; pass all -1 for the whole image. `interleave` != 0 packs all
/// samples into a single array. Returns 0 on success, negative on error.
export fn gt_read_rasters(
    handle: i32,
    index: i32,
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,
    interleave: i32,
) i32 {
    clearResult();
    const img = imageAt(handle, index) orelse return -1;

    const window: ?[4]i64 = if (x0 < 0 and y0 < 0 and x1 < 0 and y1 < 0)
        null
    else
        .{ x0, y0, x1, y1 };

    // Use the freeing wasm allocator directly: readRasters frees all of its
    // scratch (decode windows, tiles) via defer, leaving only the output
    // arrays, which we release in clearResult.
    const raster = img.readRasters(allocator, .{
        .window = window,
        .interleave = interleave != 0,
    }) catch |err| {
        return switch (err) {
            error.OutOfBounds => NEED_MORE,
            error.OutOfMemory => -10,
            error.UnsupportedCompression => -11,
            error.UnsupportedDataFormat => -12,
            else => -2,
        };
    };

    result = .{ .raster = raster };
    return 0;
}

/// Read the window as display-ready interleaved RGB (3x u8/pixel), applying the
/// PhotometricInterpretation (RGB / greyscale / palette / CMYK / YCbCr /
/// CIELab). The result is exposed like an interleaved raster with dtype u8 and
/// samples=3. Same window + streaming (NEED_MORE) semantics as gt_read_rasters.
export fn gt_read_rgb(handle: i32, index: i32, x0: i32, y0: i32, x1: i32, y1: i32) i32 {
    clearResult();
    const img = imageAt(handle, index) orelse return -1;

    const window: ?[4]i64 = if (x0 < 0 and y0 < 0 and x1 < 0 and y1 < 0)
        null
    else
        .{ x0, y0, x1, y1 };

    const rgb = img.readRGB(allocator, .{ .window = window }) catch |err| {
        return switch (err) {
            error.OutOfBounds => NEED_MORE,
            error.OutOfMemory => -10,
            error.UnsupportedCompression => -11,
            error.UnsupportedDataFormat => -12,
            error.UnsupportedPhotometric, error.MissingColorMap => -13,
            else => -2,
        };
    };

    const arrays = allocator.alloc(geotiff.TypedArray, 1) catch {
        allocator.free(rgb.data);
        return -10;
    };
    arrays[0] = .{ .u8s = rgb.data };
    result = .{ .raster = .{
        .width = rgb.width,
        .height = rgb.height,
        .samples = 3,
        .interleaved = true,
        .data = arrays,
    } };
    return 0;
}

export fn gt_result_width() i32 {
    const r = result orelse return -1;
    return @intCast(r.raster.width);
}

export fn gt_result_height() i32 {
    const r = result orelse return -1;
    return @intCast(r.raster.height);
}

export fn gt_result_samples() i32 {
    const r = result orelse return -1;
    return @intCast(r.raster.samples);
}

export fn gt_result_interleaved() i32 {
    const r = result orelse return -1;
    return if (r.raster.interleaved) 1 else 0;
}

/// Number of output arrays (1 when interleaved, else == samples).
export fn gt_result_array_count() i32 {
    const r = result orelse return -1;
    return @intCast(r.raster.data.len);
}

/// dtype code for output array `i`:
/// 0=u8 1=i8 2=u16 3=i16 4=u32 5=i32 6=f32 7=f64
export fn gt_result_dtype(i: i32) i32 {
    const r = result orelse return -1;
    if (i < 0 or i >= r.raster.data.len) return -1;
    return switch (r.raster.data[@intCast(i)]) {
        .u8s => 0,
        .i8s => 1,
        .u16s => 2,
        .i16s => 3,
        .u32s => 4,
        .i32s => 5,
        .f32s => 6,
        .f64s => 7,
    };
}

/// Element count of output array `i`.
export fn gt_result_len(i: i32) i32 {
    const r = result orelse return -1;
    if (i < 0 or i >= r.raster.data.len) return -1;
    return @intCast(r.raster.data[@intCast(i)].len());
}

/// Pointer to the raw bytes of output array `i` (native little-endian).
export fn gt_result_ptr(i: i32) ?[*]u8 {
    const r = result orelse return null;
    if (i < 0 or i >= r.raster.data.len) return null;
    return r.raster.data[@intCast(i)].bytes().ptr;
}

// --- Benchmark helpers (raw zlib inflate) -----------------------------------

var bench_out: ?[]u8 = null;

/// Inflate a zlib stream `[ptr, ptr+len)`, preallocating `expected` bytes.
/// Returns the decoded length, or -1 on error. The result buffer is retained
/// until the next call; query its address with `gt_bench_ptr`.
export fn gt_bench_inflate(ptr: [*]u8, len: usize, expected: usize) i32 {
    if (bench_out) |o| {
        allocator.free(o);
        bench_out = null;
    }
    const out = geotiff.compression.inflateZlib(allocator, ptr[0..len], &.{}, expected) catch return -1;
    bench_out = out;
    return @intCast(out.len);
}

export fn gt_bench_ptr() ?[*]u8 {
    const o = bench_out orelse return null;
    return o.ptr;
}
