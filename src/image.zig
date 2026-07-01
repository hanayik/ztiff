//! GeoTIFF sub-file image: raster reading over strips/tiles.
//!
//! Port of `geotiffimage.js` (the reading path). Tile/strip bytes are fetched
//! through a `Source` (in-memory zero-copy, or streamed on demand), so the
//! whole file need not be resident. Decoding flows:
//!   fetch block bytes -> decompress -> reverse predictor -> normalize ->
//!   scatter samples into the output raster(s).
//!
//! Output buffers are `TypedArray`s sized per sample format/bit-depth, exactly
//! as geotiff.js allocates them. Sample values are carried as f64 internally
//! (lossless for <=32-bit integers and all supported floats), matching JS where
//! every numeric value is a double.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const globals = @import("globals.zig");
const ifd_mod = @import("ifd.zig");
const Ifd = ifd_mod.Ifd;
const Value = ifd_mod.Value;
const compression = @import("compression.zig");
const jpeg = @import("jpeg.zig");
const predictor = @import("predictor.zig");
const ta = @import("typedarray.zig");
const TypedArray = ta.TypedArray;
const rgb = @import("rgb.zig");
const source_mod = @import("source.zig");
const Source = source_mod.Source;

const T = struct {
    // Tag ids used frequently.
    const ImageWidth = 256;
    const ImageLength = 257;
    const BitsPerSample = 258;
    const Compression = 259;
    const Photometric = 262;
    const StripOffsets = 273;
    const SamplesPerPixel = 277;
    const RowsPerStrip = 278;
    const StripByteCounts = 279;
    const PlanarConfiguration = 284;
    const Predictor = 317;
    const ColorMap = 320;
    const TileWidth = 322;
    const TileLength = 323;
    const TileOffsets = 324;
    const TileByteCounts = 325;
    const ExtraSamples = 338;
    const SampleFormat = 339;
    const JpegTables = 347;
    const GdalNoData = 42113;
};

pub const Raster = struct {
    width: usize,
    height: usize,
    samples: usize,
    interleaved: bool,
    /// When `interleaved`, holds a single array; otherwise one per sample.
    data: []TypedArray,
};

/// Interleaved 3-channel RGB (u8) plus the window dimensions.
pub const RGB = struct {
    width: usize,
    height: usize,
    data: []u8,
};

pub const ReadOptions = struct {
    /// [x0, y0, x1, y1] pixel window; whole image if null.
    window: ?[4]i64 = null,
    /// Sample indices to read; all samples if null.
    samples: ?[]const usize = null,
    interleave: bool = false,
    fill_value: ?f64 = null,
};

pub const Image = struct {
    source: Source,
    little_endian: bool,
    big_tiff: bool,
    ifd: *const Ifd,
    allocator: Allocator,

    pub fn init(allocator: Allocator, source: Source, little_endian: bool, big_tiff: bool, ifd: *const Ifd) Image {
        return .{
            .source = source,
            .little_endian = little_endian,
            .big_tiff = big_tiff,
            .ifd = ifd,
            .allocator = allocator,
        };
    }

    // --- Geometry & metadata accessors --------------------------------------

    pub fn width(self: Image) usize {
        const v = self.ifd.get(T.ImageWidth) orelse return 0;
        return @intCast(v.int());
    }

    pub fn height(self: Image) usize {
        const v = self.ifd.get(T.ImageLength) orelse return 0;
        return @intCast(v.int());
    }

    pub fn samplesPerPixel(self: Image) usize {
        const v = self.ifd.get(T.SamplesPerPixel) orelse return 1;
        return @intCast(v.int());
    }

    pub fn isTiled(self: Image) bool {
        return !self.ifd.has(T.StripOffsets);
    }

    pub fn planarConfiguration(self: Image) u32 {
        const v = self.ifd.get(T.PlanarConfiguration) orelse return 1;
        return @intCast(v.int());
    }

    pub fn compressionId(self: Image) u32 {
        const v = self.ifd.get(T.Compression) orelse return 1;
        return @intCast(v.int());
    }

    pub fn predictorId(self: Image) u32 {
        const v = self.ifd.get(T.Predictor) orelse return 1;
        return @intCast(v.int());
    }

    pub fn photometric(self: Image) ?u16 {
        const v = self.ifd.get(T.Photometric) orelse return null;
        return @intCast(v.int());
    }

    /// Bits per sample for sample `i` (default 8 when absent).
    pub fn bitsPerSample(self: Image, i: usize) u32 {
        const v = self.ifd.get(T.BitsPerSample) orelse return 0;
        if (i >= v.len()) return 0;
        return @intCast(v.intAt(i));
    }

    pub fn sampleFormat(self: Image, i: usize) u16 {
        const v = self.ifd.get(T.SampleFormat) orelse return 1;
        if (i >= v.len()) return 1;
        return @intCast(v.intAt(i));
    }

    pub fn sampleByteSize(self: Image, i: usize) usize {
        const bits = self.bitsPerSample(i);
        return (bits + 7) / 8;
    }

    pub fn bytesPerPixel(self: Image) usize {
        var bytes: usize = 0;
        const v = self.ifd.get(T.BitsPerSample) orelse return 0;
        for (0..v.len()) |i| bytes += self.sampleByteSize(i);
        return bytes;
    }

    pub fn tileWidth(self: Image) usize {
        if (self.isTiled()) {
            const v = self.ifd.get(T.TileWidth) orelse return 0;
            return @intCast(v.int());
        }
        return self.width();
    }

    /// Nominal tile/strip height (TileLength or RowsPerStrip, clamped to image).
    pub fn tileHeight(self: Image) usize {
        if (self.isTiled()) {
            const v = self.ifd.get(T.TileLength) orelse return 0;
            return @intCast(v.int());
        }
        if (self.ifd.get(T.RowsPerStrip)) |v| {
            const rps: usize = @intCast(v.int());
            return @min(rps, self.height());
        }
        return self.height();
    }

    /// The decoder's notion of block height (uncapped RowsPerStrip), used for
    /// predictor application — matches `defaultDecoderParameterFn`.
    fn decoderTileHeight(self: Image) usize {
        if (self.isTiled()) {
            const v = self.ifd.get(T.TileLength) orelse return 0;
            return @intCast(v.int());
        }
        if (self.ifd.get(T.RowsPerStrip)) |v| return @intCast(v.int());
        return self.height();
    }

    /// Actual pixel rows in block row `y` (truncated final strip/tile).
    pub fn blockHeight(self: Image, y: usize) usize {
        const th = self.tileHeight();
        if (self.isTiled() or (y + 1) * th <= self.height()) {
            return th;
        }
        return self.height() - (y * th);
    }

    pub fn gdalNoData(self: Image) ?f64 {
        const v = self.ifd.get(T.GdalNoData) orelse return null;
        const s = switch (v) {
            .ascii => |a| a,
            else => return null,
        };
        // Drop trailing NUL(s) and parse.
        var end = s.len;
        while (end > 0 and (s[end - 1] == 0 or s[end - 1] == '\n')) end -= 1;
        return std.fmt.parseFloat(f64, s[0..end]) catch null;
    }

    // --- Tile / strip retrieval ---------------------------------------------

    /// Grid dimensions in tiles/strips.
    pub fn tilesPerRow(self: Image) usize {
        return std.math.divCeil(usize, self.width(), self.tileWidth()) catch 0;
    }
    pub fn tilesPerCol(self: Image) usize {
        return std.math.divCeil(usize, self.height(), self.tileHeight()) catch 0;
    }

    /// The linear tile/strip index for grid cell (x, y) of the given sample's
    /// plane, honouring planar configuration.
    pub fn blockIndex(self: Image, x: usize, y: usize, sample: usize) usize {
        const per_row = self.tilesPerRow();
        if (self.planarConfiguration() == 1) return y * per_row + x;
        return sample * per_row * self.tilesPerCol() + y * per_row + x;
    }

    pub const BlockRange = struct { offset: u64, byte_count: u64 };

    /// Absolute file byte range of the tile/strip backing grid cell (x, y) for
    /// `sample`. A `byte_count` of 0 denotes a sparse (missing) block that
    /// decodes to the fill/nodata value without any file access. Streaming
    /// hosts can use this to prefetch exactly the bytes a `readRasters` will
    /// need before issuing the (synchronous) read.
    pub fn tileByteRange(self: Image, x: usize, y: usize, sample: usize) BlockRange {
        const index = self.blockIndex(x, y, sample);
        if (self.isTiled()) {
            return .{
                .offset = @intCast(self.indexedValue(T.TileOffsets, index)),
                .byte_count = @intCast(self.indexedValue(T.TileByteCounts, index)),
            };
        }
        return .{
            .offset = @intCast(self.indexedValue(T.StripOffsets, index)),
            .byte_count = @intCast(self.indexedValue(T.StripByteCounts, index)),
        };
    }

    /// Decode one tile or strip into a freshly allocated byte buffer (already
    /// normalized & predictor-reversed).
    fn getTileOrStrip(self: Image, alloc: Allocator, x: usize, y: usize, sample: usize, scratch: []u8) ![]u8 {
        const planar = self.planarConfiguration();
        const range = self.tileByteRange(x, y, sample);
        const offset = range.offset;
        const byte_count = range.byte_count;

        if (byte_count == 0) {
            const n_pixels = self.blockHeight(y) * self.tileWidth();
            const bpp = if (planar == 2) self.sampleByteSize(sample) else self.bytesPerPixel();
            const buf = try alloc.alloc(u8, n_pixels * bpp);
            const nodata = self.gdalNoData() orelse 0;
            const fmt = self.sampleFormat(sample);
            const bits = self.bitsPerSample(sample);
            const view = try ta.alloc(alloc, fmt, bits, buf.len / @max(1, self.sampleByteSize(sample)));
            view.fill(nodata);
            @memcpy(buf, view.bytes()[0..buf.len]);
            return buf;
        }

        const bpp_dec = if (planar == 2) self.sampleByteSize(sample) else self.bytesPerPixel();
        const expected = self.blockHeight(y) * self.tileWidth() * bpp_dec;

        // Fetch this block's compressed bytes through the source. Zero-copy for
        // the in-memory case; a streaming source fetches exactly this range (or
        // returns error.OutOfBounds recording the missing range for the host to
        // supply and retry).
        var slice_owned = false;
        const slice = try self.source.fetch(alloc, offset, @intCast(byte_count), &slice_owned);
        defer if (slice_owned) alloc.free(@constCast(slice));

        // decompress, hinting the exact decoded size and reusing `scratch` as
        // the streaming window (avoids a per-strip window allocation).
        var data = if (self.compressionId() == 7) blk: {
            // JPEG (7): the shared tables live in the JPEGTables tag; the block
            // is a second abbreviated stream that references them. Emitted
            // samples are interleaved with no colour transform (matches
            // geotiff.js `readRasters`).
            const tables: ?[]const u8 = if (self.ifd.get(T.JpegTables)) |v| switch (v) {
                .u8s => |b| b,
                .ascii => |b| b,
                else => null,
            } else null;
            const dec = try jpeg.decode(alloc, tables, slice);
            break :blk dec.data;
        } else try compression.decode(alloc, self.compressionId(), slice, scratch, expected);

        // reverse predictor
        const pred = self.predictorId();
        if (pred != 1) {
            const spp = self.samplesPerPixel();
            var bits_list = try alloc.alloc(u32, if (planar == 2) 1 else spp);
            defer alloc.free(bits_list);
            if (planar == 2) {
                bits_list[0] = self.bitsPerSample(sample);
            } else {
                for (0..spp) |i| bits_list[i] = self.bitsPerSample(i);
            }
            try predictor.applyPredictor(
                alloc,
                data,
                pred,
                self.tileWidth(),
                self.decoderTileHeight(),
                bits_list,
                planar,
                self.little_endian,
            );
        }

        // normalization for sub-byte / non-standard sample widths
        const fmt = self.sampleFormat(0);
        const bits = self.bitsPerSample(0);
        if (needsNormalization(fmt, bits)) {
            const normalized = try normalizeArray(
                alloc,
                data,
                fmt,
                planar,
                self.samplesPerPixel(),
                bits,
                self.tileWidth(),
                self.blockHeight(y),
                self.little_endian,
            );
            alloc.free(data);
            data = normalized;
        }

        return data;
    }

    /// Read element `index` of an array-typed tag as i64.
    fn indexedValue(self: Image, tag: u16, index: usize) i64 {
        const v = self.ifd.get(tag) orelse return 0;
        if (index >= v.len()) return 0;
        return v.intAt(index);
    }

    // --- Public raster reading ----------------------------------------------

    pub fn readRasters(self: Image, alloc: Allocator, options: ReadOptions) !Raster {
        const iw: i64 = @intCast(self.width());
        const ih: i64 = @intCast(self.height());
        const win = options.window orelse [4]i64{ 0, 0, iw, ih };
        if (win[0] > win[2] or win[1] > win[3]) return error.InvalidSubset;

        const win_w: usize = @intCast(win[2] - win[0]);
        const win_h: usize = @intCast(win[3] - win[1]);
        const num_pixels = win_w * win_h;
        const spp = self.samplesPerPixel();

        // Resolve sample selection.
        var samples_buf: []usize = undefined;
        var owned_samples = false;
        if (options.samples) |s| {
            for (s) |si| if (si >= spp) return error.InvalidSampleIndex;
            samples_buf = try alloc.dupe(usize, s);
            owned_samples = true;
        } else {
            samples_buf = try alloc.alloc(usize, spp);
            owned_samples = true;
            for (0..spp) |i| samples_buf[i] = i;
        }
        defer if (owned_samples) alloc.free(samples_buf);
        const samples = samples_buf;

        // Allocate output arrays.
        var arrays: []TypedArray = undefined;
        // On error (including a streaming source's `error.OutOfBounds` retry),
        // release any output arrays already allocated so the caller can retry
        // without leaking.
        var arrays_ready = false;
        errdefer if (arrays_ready) {
            for (arrays) |arr| switch (arr) {
                inline else => |v| alloc.free(v),
            };
            alloc.free(arrays);
        };
        if (options.interleave) {
            // Use the max format/bits across all samples.
            var max_format: u16 = 1;
            var max_bits: u32 = 8;
            if (self.ifd.get(T.SampleFormat)) |v| {
                max_format = 1;
                for (0..v.len()) |i| max_format = @max(max_format, @as(u16, @intCast(v.intAt(i))));
            }
            if (self.ifd.get(T.BitsPerSample)) |v| {
                max_bits = 0;
                for (0..v.len()) |i| max_bits = @max(max_bits, @as(u32, @intCast(v.intAt(i))));
            }
            arrays = try alloc.alloc(TypedArray, 1);
            arrays[0] = try ta.alloc(alloc, max_format, max_bits, num_pixels * samples.len);
            if (options.fill_value) |fv| arrays[0].fill(fv);
        } else {
            arrays = try alloc.alloc(TypedArray, samples.len);
            for (samples, 0..) |s, i| {
                arrays[i] = try ta.alloc(alloc, self.sampleFormat(s), self.bitsPerSample(s), num_pixels);
                if (options.fill_value) |fv| arrays[i].fill(fv);
            }
        }
        arrays_ready = true;

        // Reusable decompression window, allocated once per read and shared by
        // every tile/strip (matters most for Zstd's multi-MB window).
        const ssz = compression.scratchSize(self.compressionId());
        const scratch: []u8 = if (ssz > 0) try alloc.alloc(u8, ssz) else &.{};
        defer if (ssz > 0) alloc.free(scratch);

        try self.readInto(alloc, win, samples, arrays, options.interleave, scratch);

        return .{
            .width = win_w,
            .height = win_h,
            .samples = samples.len,
            .interleaved = options.interleave,
            .data = arrays,
        };
    }

    /// Interleaved, display-ready RGB (3x u8 per pixel), applying the image's
    /// PhotometricInterpretation. Port of geotiff.js `readRGB`: RGB is returned
    /// as-is; greyscale (white/black-is-zero), palette, CMYK, YCbCr and CIELab
    /// are converted via `rgb.zig`. `options` accepts the same window as
    /// `readRasters` (interleave/samples are ignored — output is always RGB).
    pub fn readRGB(self: Image, alloc: Allocator, options: ReadOptions) !RGB {
        const photo: u16 = self.photometric() orelse 2;

        // Decode all samples, interleaved, over the requested window.
        const raster = try self.readRasters(alloc, .{
            .window = options.window,
            .samples = null,
            .interleave = true,
            .fill_value = options.fill_value,
        });
        defer {
            for (raster.data) |arr| switch (arr) {
                inline else => |v| alloc.free(v),
            };
            alloc.free(raster.data);
        }
        const src = raster.data[0];
        const n = src.len();

        // Materialize the interleaved samples as f64 for the pure converters.
        const f = try alloc.alloc(f64, n);
        defer alloc.free(f);
        for (0..n) |i| f[i] = src.get(i);

        const bits = self.bitsPerSample(0);
        const max = std.math.pow(f64, 2.0, @floatFromInt(bits));

        const data: []u8 = switch (photo) {
            0 => try rgb.fromWhiteIsZero(alloc, f, max),
            1 => try rgb.fromBlackIsZero(alloc, f, max),
            2 => try fromRGB(alloc, f, self.samplesPerPixel()),
            3 => blk: {
                const cm = self.ifd.get(T.ColorMap) orelse return error.MissingColorMap;
                const cmap = switch (cm) {
                    .u16s => |v| v,
                    else => return error.MissingColorMap,
                };
                break :blk try rgb.fromPalette(alloc, f, cmap);
            },
            5 => try rgb.fromCMYK(alloc, f),
            6 => try rgb.fromYCbCr(alloc, f),
            8 => try rgb.fromCIELab(alloc, f),
            else => return error.UnsupportedPhotometric,
        };
        return .{ .width = raster.width, .height = raster.height, .data = data };
    }

    fn readInto(
        self: Image,
        alloc: Allocator,
        window: [4]i64,
        samples: []const usize,
        arrays: []TypedArray,
        interleave: bool,
        scratch: []u8,
    ) !void {
        const tw = self.tileWidth();
        const th = self.tileHeight();
        const iw = self.width();
        const ih = self.height();
        const planar = self.planarConfiguration();

        const min_x_tile: usize = @intCast(@max(@divFloor(window[0], @as(i64, @intCast(tw))), 0));
        const max_x_tile: usize = @intCast(@min(
            std.math.divCeil(i64, window[2], @as(i64, @intCast(tw))) catch 0,
            @as(i64, @intCast(std.math.divCeil(usize, iw, tw) catch 0)),
        ));
        const min_y_tile: usize = @intCast(@max(@divFloor(window[1], @as(i64, @intCast(th))), 0));
        const max_y_tile: usize = @intCast(@min(
            std.math.divCeil(i64, window[3], @as(i64, @intCast(th))) catch 0,
            @as(i64, @intCast(std.math.divCeil(usize, ih, th) catch 0)),
        ));
        const window_width: usize = @intCast(window[2] - window[0]);

        // Per-sample source offsets (planar config 1) and readers.
        const src_sample_offsets = try alloc.alloc(usize, samples.len);
        defer alloc.free(src_sample_offsets);
        for (samples, 0..) |s, i| {
            if (planar == 1) {
                var bitsum: u32 = 0;
                for (0..s) |k| bitsum += self.bitsPerSample(k);
                src_sample_offsets[i] = bitsum / 8;
            } else {
                src_sample_offsets[i] = 0;
            }
        }

        var y_tile = min_y_tile;
        while (y_tile < max_y_tile) : (y_tile += 1) {
            var x_tile = min_x_tile;
            while (x_tile < max_x_tile) : (x_tile += 1) {
                if (planar == 1) {
                    // One tile/strip backs every sample: decode it once.
                    const tile = try self.getTileOrStrip(alloc, x_tile, y_tile, 0, scratch);
                    defer alloc.free(tile);

                    // Fast path: interleaved output whose pixel layout is
                    // byte-identical to the decoded chunky block (the common
                    // 8-bit RGB histopathology case). Copy whole rows with
                    // memcpy instead of the per-sample f64 scatter.
                    if (interleave) {
                        if (self.canBlitInterleaved(samples)) |es| {
                            self.blitInterleavedBlock(tile, x_tile, y_tile, window, window_width, arrays[0], es);
                            continue;
                        }
                    }
                    for (samples, 0..) |sample, si| {
                        self.scatterSample(
                            tile,
                            sample,
                            si,
                            self.bytesPerPixel(),
                            src_sample_offsets[si],
                            x_tile,
                            y_tile,
                            window,
                            window_width,
                            samples.len,
                            arrays,
                            interleave,
                        );
                    }
                } else {
                    // planar == 2: each sample lives in its own plane/tile.
                    for (samples, 0..) |sample, si| {
                        const tile = try self.getTileOrStrip(alloc, x_tile, y_tile, sample, scratch);
                        defer alloc.free(tile);
                        self.scatterSample(
                            tile,
                            sample,
                            si,
                            self.sampleByteSize(sample),
                            0,
                            x_tile,
                            y_tile,
                            window,
                            window_width,
                            samples.len,
                            arrays,
                            interleave,
                        );
                    }
                }
            }
        }
    }

    /// Byte size of a sample that can be raw-copied (no f64 round-trip) into
    /// its output array: integer 8/16/32-bit or float 32/64-bit, where the
    /// output element type matches the source exactly. Returns null for
    /// sub-byte, odd, or float16 samples (which need normalization / widening).
    fn rawCopyElemSize(self: Image, sample: usize) ?usize {
        const fmt = self.sampleFormat(sample);
        const bits = self.bitsPerSample(sample);
        if (needsNormalization(fmt, bits)) return null;
        switch (fmt) {
            1, 2 => if (bits == 8 or bits == 16 or bits == 32) return bits / 8,
            3 => {
                // float16 is widened to f32 on read, so it is not a raw copy.
                if (bits == 32) return 4;
                if (bits == 64) return 8;
            },
            else => {},
        }
        return null;
    }

    /// Whether an interleaved read can be satisfied by copying whole rows of the
    /// chunky (planar config 1) block straight into the output. Requires all
    /// samples selected in natural order, uniform raw-copyable element size, and
    /// matching endianness. Returns that element size, else null.
    fn canBlitInterleaved(self: Image, samples: []const usize) ?usize {
        const spp = self.samplesPerPixel();
        if (self.planarConfiguration() != 1) return null;
        if (samples.len != spp) return null;
        for (samples, 0..) |s, i| if (s != i) return null;
        const es = self.rawCopyElemSize(0) orelse return null;
        for (0..spp) |i| {
            const e = self.rawCopyElemSize(i) orelse return null;
            if (e != es) return null;
        }
        if (!(es == 1 or self.little_endian == (builtin.cpu.arch.endian() == .little))) return null;
        return es;
    }

    const Bounds = struct {
        first_line: usize,
        first_col: usize,
        xstart: i64,
        xmax: i64,
        ystart: i64,
        ymax: i64,
    };

    /// Source-space bounds of the intersection between block (x_tile,y_tile)
    /// and the requested window. Shared by the fast blit and the f64 scatter.
    fn blockBounds(self: Image, x_tile: usize, y_tile: usize, window: [4]i64) Bounds {
        const tw = self.tileWidth();
        const th = self.tileHeight();
        const iw = self.width();
        const ih = self.height();
        const block_h = self.blockHeight(y_tile);
        const first_line = y_tile * th;
        const first_col = x_tile * tw;
        const last_line = first_line + block_h;
        const last_col = (x_tile + 1) * tw;
        const ymax = minOf3i(
            @as(i64, @intCast(block_h)),
            @as(i64, @intCast(block_h)) - (@as(i64, @intCast(last_line)) - window[3]),
            @as(i64, @intCast(ih)) - @as(i64, @intCast(first_line)),
        );
        const xmax = minOf3i(
            @as(i64, @intCast(tw)),
            @as(i64, @intCast(tw)) - (@as(i64, @intCast(last_col)) - window[2]),
            @as(i64, @intCast(iw)) - @as(i64, @intCast(first_col)),
        );
        return .{
            .first_line = first_line,
            .first_col = first_col,
            .xstart = @max(0, window[0] - @as(i64, @intCast(first_col))),
            .xmax = xmax,
            .ystart = @max(0, window[1] - @as(i64, @intCast(first_line))),
            .ymax = ymax,
        };
    }

    /// Fast path: memcpy each intersecting row of a chunky block directly into
    /// the interleaved output. `es` is the (uniform) per-sample byte size.
    fn blitInterleavedBlock(
        self: Image,
        tile: []const u8,
        x_tile: usize,
        y_tile: usize,
        window: [4]i64,
        window_width: usize,
        out: TypedArray,
        es: usize,
    ) void {
        const tw = self.tileWidth();
        const spp = self.samplesPerPixel();
        const pixel_bytes = spp * es; // == bytesPerPixel for uniform samples
        const b = self.blockBounds(x_tile, y_tile, window);
        if (b.xmax <= b.xstart) return;
        const count: usize = @intCast(b.xmax - b.xstart);
        const dst = out.bytes();
        const first_line_i: i64 = @intCast(b.first_line);
        const first_col_i: i64 = @intCast(b.first_col);

        var y = b.ystart;
        while (y < b.ymax) : (y += 1) {
            const yu: usize = @intCast(y);
            const out_row: usize = @intCast(y + first_line_i - window[1]);
            const out_col0: usize = @intCast(b.xstart + first_col_i - window[0]);
            const src_byte = (yu * tw + @as(usize, @intCast(b.xstart))) * pixel_bytes;
            const dst_byte = (out_row * window_width + out_col0) * pixel_bytes;
            const n = count * pixel_bytes;
            @memcpy(dst[dst_byte..][0..n], tile[src_byte..][0..n]);
        }
    }

    /// Scatter one sample from a decoded tile/strip buffer into the output
    /// raster(s). Pure aside from the writes into `arrays`.
    fn scatterSample(
        self: Image,
        tile: []const u8,
        sample: usize,
        si: usize,
        bpp: usize,
        src_sample_offset: usize,
        x_tile: usize,
        y_tile: usize,
        window: [4]i64,
        window_width: usize,
        nsamples: usize,
        arrays: []TypedArray,
        interleave: bool,
    ) void {
        const tw = self.tileWidth();
        const little = self.little_endian;
        const b = self.blockBounds(x_tile, y_tile, window);
        const first_line_i: i64 = @intCast(b.first_line);
        const first_col_i: i64 = @intCast(b.first_col);

        // Fast path: raw byte copy when the sample maps directly onto its output
        // element (no f64 round-trip, no per-sample coercion). Falls back to the
        // geotiff.js-faithful f64 loop for sub-byte / mismatched cases.
        if (self.rawCopyElemSize(sample)) |es| {
            if (es == 1 or little == (builtin.cpu.arch.endian() == .little)) {
                if (b.xmax > b.xstart) {
                    const count: usize = @intCast(b.xmax - b.xstart);
                    var y = b.ystart;
                    while (y < b.ymax) : (y += 1) {
                        const yu: usize = @intCast(y);
                        const out_row: usize = @intCast(y + first_line_i - window[1]);
                        const out_col0: usize = @intCast(b.xstart + first_col_i - window[0]);
                        const src_row = (yu * tw + @as(usize, @intCast(b.xstart))) * bpp + src_sample_offset;
                        if (interleave) {
                            const dst = arrays[0].bytes();
                            var elem = (out_row * window_width + out_col0) * nsamples + si;
                            var sbyte = src_row;
                            var i: usize = 0;
                            while (i < count) : (i += 1) {
                                @memcpy(dst[elem * es ..][0..es], tile[sbyte..][0..es]);
                                elem += nsamples;
                                sbyte += bpp;
                            }
                        } else {
                            const dst = arrays[si].bytes();
                            const dbase = out_row * window_width + out_col0;
                            if (bpp == es and src_sample_offset == 0) {
                                // Source and destination both contiguous: one memcpy.
                                @memcpy(dst[dbase * es ..][0 .. count * es], tile[src_row..][0 .. count * es]);
                            } else {
                                var elem = dbase;
                                var sbyte = src_row;
                                var i: usize = 0;
                                while (i < count) : (i += 1) {
                                    @memcpy(dst[elem * es ..][0..es], tile[sbyte..][0..es]);
                                    elem += 1;
                                    sbyte += bpp;
                                }
                            }
                        }
                    }
                }
                return;
            }
        }

        const fmt = self.sampleFormat(sample);
        const bits = self.bitsPerSample(sample);

        var y: i64 = b.ystart;
        while (y < b.ymax) : (y += 1) {
            var x: i64 = b.xstart;
            while (x < b.xmax) : (x += 1) {
                const yu: usize = @intCast(y);
                const xu: usize = @intCast(x);
                const pixel_offset = (yu * tw + xu) * bpp;
                const value = readSampleValue(
                    tile,
                    pixel_offset + src_sample_offset,
                    fmt,
                    bits,
                    little,
                );
                const out_row: usize = @intCast(y + first_line_i - window[1]);
                const out_col: usize = @intCast(x + first_col_i - window[0]);
                if (interleave) {
                    const wc = (out_row * window_width + out_col) * nsamples + si;
                    arrays[0].set(wc, value);
                } else {
                    const wc = out_row * window_width + out_col;
                    arrays[si].set(wc, value);
                }
            }
        }
    }
};

fn minOf3i(a: i64, b: i64, c: i64) i64 {
    return @min(a, @min(b, c));
}

/// Photometric RGB: keep the first 3 channels of each pixel as u8. `spp` is the
/// interleaved sample count (>= 3). Mirrors geotiff.js returning the raster
/// unchanged for PhotometricInterpretation == RGB.
fn fromRGB(alloc: Allocator, raster: []const f64, spp: usize) ![]u8 {
    if (spp < 3) return error.UnsupportedDataFormat;
    const pixels = raster.len / spp;
    const out = try alloc.alloc(u8, pixels * 3);
    var i: usize = 0;
    var j: usize = 0;
    while (i + spp <= raster.len) : ({
        i += spp;
        j += 3;
    }) {
        out[j] = clampToU8(raster[i]);
        out[j + 1] = clampToU8(raster[i + 1]);
        out[j + 2] = clampToU8(raster[i + 2]);
    }
    return out;
}

fn clampToU8(v: f64) u8 {
    if (v <= 0) return 0;
    if (v >= 255) return 255;
    return @intFromFloat(v);
}

/// Read a single sample value as f64 from `buffer` at `byte_offset`.
fn readSampleValue(buffer: []const u8, byte_offset: usize, format: u16, bits: u32, little: bool) f64 {
    const endian: std.builtin.Endian = if (little) .little else .big;
    switch (format) {
        1 => {
            if (bits <= 8) return @floatFromInt(buffer[byte_offset]);
            if (bits <= 16) return @floatFromInt(std.mem.readInt(u16, buffer[byte_offset..][0..2], endian));
            if (bits <= 32) return @floatFromInt(std.mem.readInt(u32, buffer[byte_offset..][0..4], endian));
        },
        2 => {
            if (bits <= 8) return @floatFromInt(@as(i8, @bitCast(buffer[byte_offset])));
            if (bits <= 16) return @floatFromInt(std.mem.readInt(i16, buffer[byte_offset..][0..2], endian));
            if (bits <= 32) return @floatFromInt(std.mem.readInt(i32, buffer[byte_offset..][0..4], endian));
        },
        3 => {
            switch (bits) {
                16 => return halfToFloat(std.mem.readInt(u16, buffer[byte_offset..][0..2], endian)),
                32 => return @as(f64, @as(f32, @bitCast(std.mem.readInt(u32, buffer[byte_offset..][0..4], endian)))),
                64 => return @bitCast(std.mem.readInt(u64, buffer[byte_offset..][0..8], endian)),
                else => {},
            }
        },
        else => {},
    }
    return 0;
}

/// IEEE-754 half-precision to f64.
fn halfToFloat(h: u16) f64 {
    const f: f16 = @bitCast(h);
    return @floatCast(f);
}

/// Mirror of `needsNormalization` in geotiffimage.js.
fn needsNormalization(format: u16, bits: u32) bool {
    if ((format == 1 or format == 2) and bits <= 32 and bits % 8 == 0) return false;
    if (format == 3 and (bits == 16 or bits == 32 or bits == 64)) return false;
    return true;
}

/// Mirror of `normalizeArray` (unsigned-integer path). Expands sub-byte / odd
/// bit-depth samples into full-width elements. Format 3 normalization is a
/// no-op in geotiff.js (float16 handled at read time), so we only handle
/// format 1; for other cases we return a copy unchanged.
fn normalizeArray(
    alloc: Allocator,
    in_buffer: []const u8,
    format: u16,
    planar_configuration: u32,
    samples_per_pixel: usize,
    bits_per_sample: u32,
    tile_width: usize,
    tile_height: usize,
    little: bool,
) ![]u8 {
    if (format != 1) return alloc.dupe(u8, in_buffer);

    const out_count = if (planar_configuration == 2)
        tile_height * tile_width
    else
        tile_height * tile_width * samples_per_pixel;
    const samples_to_transfer: usize = if (planar_configuration == 2) 1 else samples_per_pixel;

    const out = try ta.alloc(alloc, format, bits_per_sample, out_count);

    const bit_mask: u32 = if (bits_per_sample >= 32)
        0xFFFF_FFFF
    else
        (@as(u32, 1) << @intCast(bits_per_sample)) - 1;

    const pixel_bit_skip: usize = if (planar_configuration == 1)
        samples_per_pixel * bits_per_sample
    else
        bits_per_sample;

    var bits_per_line = tile_width * pixel_bit_skip;
    if ((bits_per_line & 7) != 0) {
        bits_per_line = (bits_per_line + 7) & ~@as(usize, 7);
    }

    for (0..tile_height) |y| {
        const line_bit_offset = y * bits_per_line;
        for (0..tile_width) |x| {
            const pixel_bit_offset = line_bit_offset + x * samples_to_transfer * bits_per_sample;
            for (0..samples_to_transfer) |i| {
                const bit_offset = pixel_bit_offset + i * bits_per_sample;
                const out_index = ((y * tile_width + x) * samples_to_transfer) + i;
                const byte_offset = bit_offset / 8;
                const inner_bit_offset: u32 = @intCast(bit_offset % 8);

                var v: u32 = 0;
                if (inner_bit_offset + bits_per_sample <= 8) {
                    v = (@as(u32, in_buffer[byte_offset]) >> @intCast(8 - bits_per_sample - inner_bit_offset)) & bit_mask;
                } else if (inner_bit_offset + bits_per_sample <= 16) {
                    const raw = readU16(in_buffer, byte_offset, little);
                    v = (@as(u32, raw) >> @intCast(16 - bits_per_sample - inner_bit_offset)) & bit_mask;
                } else if (inner_bit_offset + bits_per_sample <= 24) {
                    const raw = (@as(u32, readU16(in_buffer, byte_offset, little)) << 8) | @as(u32, in_buffer[byte_offset + 2]);
                    v = (raw >> @intCast(24 - bits_per_sample - inner_bit_offset)) & bit_mask;
                } else {
                    const raw = readU32(in_buffer, byte_offset, little);
                    v = (raw >> @intCast(32 - bits_per_sample - inner_bit_offset)) & bit_mask;
                }
                out.set(out_index, @floatFromInt(v));
            }
        }
    }

    // Return owned bytes copy (out lives in arena; we want a plain []u8).
    return alloc.dupe(u8, out.bytes());
}

fn readU16(buf: []const u8, off: usize, little: bool) u16 {
    // geotiff.js normalizeArray uses DataView.getUint16 with default (big-endian)!
    // The original code calls view.getUint16(byteOffset) without endianness,
    // which defaults to big-endian. Match that exactly.
    _ = little;
    return std.mem.readInt(u16, buf[off..][0..2], .big);
}

fn readU32(buf: []const u8, off: usize, little: bool) u32 {
    _ = little;
    return std.mem.readInt(u32, buf[off..][0..4], .big);
}
