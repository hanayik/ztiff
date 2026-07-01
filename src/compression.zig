//! Block decompression for the TIFF compression schemes geotiff.js supports
//! with pure code: raw (1), LZW (5), Deflate/zlib (8, 32946), PackBits (32773)
//! and Zstandard (50000). Each decoder is a pure `bytes in -> owned bytes out`
//! function.
//!
//! Deflate uses our own in-memory inflate (`inflate.zig`), which is faster than
//! both `std.compress.flate` and pako/zlib for this workload (whole block in
//! memory, known output size). JPEG (7) is handled directly in `image.zig`
//! (it needs the JPEGTables tag), see `jpeg.zig`. LERC (34887) and WebP (50001)
//! are still out of scope here; `decode` returns `error.UnsupportedCompression`
//! for them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const inflate = @import("inflate.zig");

pub const Compression = enum(u32) {
    none = 1,
    lzw = 5,
    jpeg_old = 6,
    jpeg = 7,
    deflate = 8,
    packbits = 32773,
    adobe_deflate = 32946,
    lerc = 34887,
    zstd = 50000,
    webp = 50001,
    _,
};

/// Scratch size (bytes) the streaming codecs need for their sliding window.
/// Reused across all blocks of one image to avoid per-strip (re)allocation —
/// crucial for Zstd, whose window is multiple megabytes.
pub fn scratchSize(compression: u32) usize {
    return switch (@as(Compression, @enumFromInt(compression))) {
        .deflate, .adobe_deflate => std.compress.flate.max_window_len,
        .zstd => std.compress.zstd.default_window_len + std.compress.zstd.block_size_max,
        else => 0,
    };
}

/// Decompress one block according to `compression`.
///
/// `scratch` is a caller-owned reusable window buffer (size `scratchSize`);
/// pass an empty slice to have the streaming codecs allocate their own.
/// `expected` is an output size hint (0 = unknown) used to preallocate the
/// result exactly and skip the grow-and-copy of dynamic sizing.
pub fn decode(alloc: Allocator, compression: u32, input: []const u8, scratch: []u8, expected: usize) ![]u8 {
    return switch (@as(Compression, @enumFromInt(compression))) {
        .none => try alloc.dupe(u8, input),
        .lzw => try lzw(alloc, input),
        .packbits => try packbits(alloc, input),
        .deflate, .adobe_deflate => try inflateZlib(alloc, input, scratch, expected),
        .zstd => try zstd(alloc, input, scratch, expected),
        else => error.UnsupportedCompression,
    };
}

/// Read all remaining bytes from a decompressor reader, preallocating `expected`
/// bytes (when > 0) so the common case is a single allocation and no resizes.
fn drain(alloc: Allocator, reader: *std.Io.Reader, expected: usize) ![]u8 {
    if (expected == 0) return reader.allocRemaining(alloc, .unlimited);
    var aw = std.Io.Writer.Allocating.init(alloc);
    errdefer aw.deinit();
    try aw.ensureUnusedCapacity(expected);
    _ = try reader.streamRemaining(&aw.writer);
    return aw.toOwnedSlice();
}

// --- Deflate (zlib-wrapped) --------------------------------------------------

pub fn inflateZlib(alloc: Allocator, input: []const u8, scratch: []u8, expected: usize) ![]u8 {
    // When the decompressed size is known (the common TIFF strip/tile case),
    // use our specialized in-memory inflate (faster than the streaming std
    // decoder). Fall back to std for the unknown-size path.
    if (expected != 0) {
        return inflate.inflateZlibKnown(alloc, input, expected) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidDeflateStream,
        };
    }
    const flate = std.compress.flate;
    var reader = std.Io.Reader.fixed(input);
    var owned: ?[]u8 = null;
    defer if (owned) |w| alloc.free(w);
    const window = if (scratch.len >= flate.max_window_len) scratch else blk: {
        const w = try alloc.alloc(u8, flate.max_window_len);
        owned = w;
        break :blk w;
    };
    var decomp = flate.Decompress.init(&reader, .zlib, window);
    return drain(alloc, &decomp.reader, expected);
}

// --- Zstandard ---------------------------------------------------------------

pub fn zstd(alloc: Allocator, input: []const u8, scratch: []u8, expected: usize) ![]u8 {
    const z = std.compress.zstd;
    const need = z.default_window_len + z.block_size_max;
    var reader = std.Io.Reader.fixed(input);
    var owned: ?[]u8 = null;
    defer if (owned) |w| alloc.free(w);
    // Decompress.init requires the buffer to hold the sliding window plus one
    // max-size block.
    const window = if (scratch.len >= need) scratch else blk: {
        const w = try alloc.alloc(u8, need);
        owned = w;
        break :blk w;
    };
    var decomp = z.Decompress.init(&reader, window, .{});
    return drain(alloc, &decomp.reader, expected);
}

// --- PackBits ----------------------------------------------------------------

pub fn packbits(alloc: Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const header: i8 = @bitCast(input[i]);
        if (header < 0) {
            if (header == -128) continue; // no-op per TIFF spec
            const next = input[i + 1];
            const repeat: usize = @intCast(@as(i32, -@as(i32, header)) + 1);
            try out.appendNTimes(alloc, next, repeat);
            i += 1;
        } else {
            const literal: usize = @intCast(@as(i32, header) + 1);
            try out.appendSlice(alloc, input[i + 1 .. i + 1 + literal]);
            i += literal;
        }
    }
    return out.toOwnedSlice(alloc);
}

// --- LZW (TIFF variant, MSB-first, variable code width) ----------------------

const LZW_MIN_BITS: u6 = 9;
const LZW_CLEAR_CODE: u32 = 256;
const LZW_EOI_CODE: u32 = 257;
const LZW_MAX_BYTELENGTH: u6 = 12;

/// Read a big-endian bit run of `length` bits starting at bit `position`.
/// Faithful port of `getByte` from lzw.js.
fn lzwGetByte(array: []const u8, position: usize, length: usize) u32 {
    const d = position % 8;
    const a = position / 8;
    const de = 8 - d;
    const ef = @as(i64, @intCast(position + length)) - @as(i64, @intCast((a + 1) * 8));
    var fg = @as(i64, @intCast(8 * (a + 2))) - @as(i64, @intCast(position + length));
    const dg = @as(i64, @intCast((a + 2) * 8)) - @as(i64, @intCast(position));
    if (fg < 0) fg = 0;
    if (a >= array.len) return LZW_EOI_CODE;

    var chunk1: u32 = @as(u32, array[a]) & ((@as(u32, 1) << @intCast(8 - d)) - 1);
    chunk1 <<= @intCast(@as(i64, @intCast(length)) - @as(i64, @intCast(de)));
    var chunks: u32 = chunk1;
    if (a + 1 < array.len) {
        var chunk2: u32 = @as(u32, array[a + 1]) >> @intCast(fg);
        const sh = @as(i64, @intCast(length)) - dg;
        if (sh > 0) chunk2 <<= @intCast(sh);
        chunks += chunk2;
    }
    if (ef > 8 and a + 2 < array.len) {
        const hi = @as(i64, @intCast((a + 3) * 8)) - @as(i64, @intCast(position + length));
        const chunk3: u32 = @as(u32, array[a + 2]) >> @intCast(hi);
        chunks += chunk3;
    }
    return chunks;
}

pub fn lzw(alloc: Allocator, input: []const u8) ![]u8 {
    // TIFF LZW uses codes up to 12 bits. With early code-width change the
    // dictionary length can reach ~4095 before a clear code, so the tables
    // must hold 4096 entries (geotiff.js relies on JS's silent out-of-bounds
    // no-ops with a 4093-length array; in Zig we size correctly and guard).
    const DICT_CAP: u32 = 4096;
    var dictionary_index = [_]u16{0} ** DICT_CAP;
    var dictionary_char = [_]u8{0} ** DICT_CAP;
    for (0..258) |i| {
        dictionary_index[i] = 4096;
        // Codes 256 (CLEAR) and 257 (EOI) never emit a literal; JS masks the
        // assignment into a Uint8Array (256->0, 257->1). Match that with a
        // truncating store rather than a checked cast.
        dictionary_char[i] = @truncate(i);
    }
    var dictionary_length: u32 = 258;
    var byte_length: u6 = LZW_MIN_BITS;
    var position: usize = 0;

    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(alloc);

    // Reusable scratch for reversed dictionary expansions.
    var rev = std.ArrayList(u8).empty;
    defer rev.deinit(alloc);

    const State = struct {
        fn getDictReversed(out: *std.ArrayList(u8), a: Allocator, idx: *const [DICT_CAP]u16, ch: *const [DICT_CAP]u8, n0: u32) !void {
            out.clearRetainingCapacity();
            var n = n0;
            // Guard against a malformed/cyclic chain: the chain strictly
            // decreases for valid streams, so it cannot exceed DICT_CAP steps.
            var steps: u32 = 0;
            while (n != 4096) : (n = idx[n]) {
                if (n >= DICT_CAP) return error.LzwInvalidCode;
                try out.append(a, ch[n]);
                steps += 1;
                if (steps > DICT_CAP) return error.LzwCorruptCode;
            }
        }
    };

    var has_old = false;
    var old_code: u32 = 0;

    var code = lzwGetByte(input, position, byte_length);
    position += byte_length;

    while (code != LZW_EOI_CODE) {
        if (code == LZW_CLEAR_CODE) {
            dictionary_length = 258;
            byte_length = LZW_MIN_BITS;
            code = lzwGetByte(input, position, byte_length);
            position += byte_length;
            while (code == LZW_CLEAR_CODE) {
                code = lzwGetByte(input, position, byte_length);
                position += byte_length;
            }
            if (code == LZW_EOI_CODE) break;
            if (code > LZW_CLEAR_CODE) return error.LzwCorruptCode;
            try State.getDictReversed(&rev, alloc, &dictionary_index, &dictionary_char, code);
            try appendReversed(&result, alloc, rev.items);
            old_code = code;
            has_old = true;
        } else if (code < dictionary_length) {
            try State.getDictReversed(&rev, alloc, &dictionary_index, &dictionary_char, code);
            try appendReversed(&result, alloc, rev.items);
            if (has_old and dictionary_length < DICT_CAP) {
                // last char of `code`'s expansion == rev.items[len-1] (the root)
                dictionary_char[dictionary_length] = rev.items[rev.items.len - 1];
                dictionary_index[dictionary_length] = @intCast(old_code);
                dictionary_length += 1;
            }
            old_code = code;
            has_old = true;
        } else {
            if (!has_old) return error.LzwInvalidCode;
            try State.getDictReversed(&rev, alloc, &dictionary_index, &dictionary_char, old_code);
            // oldVal reversed in rev.items; geotiff pushes oldVal then its root char
            const last = rev.items[rev.items.len - 1];
            try appendReversed(&result, alloc, rev.items);
            try result.append(alloc, last);
            if (dictionary_length < DICT_CAP) {
                dictionary_char[dictionary_length] = last;
                dictionary_index[dictionary_length] = @intCast(old_code);
                dictionary_length += 1;
            }
            old_code = code;
            has_old = true;
        }

        if (dictionary_length + 1 >= (@as(u32, 1) << @as(u5, @intCast(byte_length)))) {
            if (byte_length == LZW_MAX_BYTELENGTH) {
                has_old = false;
            } else {
                byte_length += 1;
            }
        }
        code = lzwGetByte(input, position, byte_length);
        position += byte_length;
    }
    return result.toOwnedSlice(alloc);
}

/// `rev` holds the expansion in reverse order; emit it forwards.
fn appendReversed(dest: *std.ArrayList(u8), alloc: Allocator, rev: []const u8) !void {
    var i: usize = rev.len;
    while (i > 0) {
        i -= 1;
        try dest.append(alloc, rev[i]);
    }
}

test "packbits round-trip example" {
    // From the TIFF spec: literal 'AA' (header 1), run of 3 'B' (header -2... )
    // Build: [0]=1 -> copy 2 bytes 'A','A'; then [-2]=0xFE -> repeat next 3x
    const input = [_]u8{ 0x01, 'A', 'A', 0xFE, 'B' };
    const out = try packbits(std.testing.allocator, &input);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualSlices(u8, "AABBB", out);
}

test "lzw decodes a real GDAL strip (strip 0 of lzw.tiff)" {
    // First strip of tests/fixtures/lzw.tiff: 1 row x 539 px x 15 samples x 2
    // bytes = 16170 bytes uncompressed.
    const strip = [_]u8{
        128, 0, 32, 80, 56, 36, 22, 13, 7, 132, 66, 97, 80, 184, 100, 54, 29, 15, 136, 68, 98, 81, 56, 164, 86, 45, 23, 140, 70, 99, 81, 184, 228, 118, 61, 31, 144, 72, 100, 82, 57, 36, 150, 77, 39, 148, 74, 101, 82, 185, 100, 182, 93, 47, 152, 76, 102, 83, 57, 164, 214, 109, 55, 156, 78, 103, 83, 185, 228, 246, 125, 63, 160, 80, 104, 84, 58, 37, 22, 141, 71, 164, 82, 105, 84, 186, 101, 54, 157, 79, 168, 84, 106, 85, 58, 165, 86, 173, 87, 172, 86, 107, 85, 186, 229, 118, 189, 95, 176, 88, 108, 86, 59, 37, 150, 205, 103, 180, 90, 109, 86, 187, 101, 182, 221, 111, 184, 92, 110, 87, 59, 165, 214, 237, 119, 188, 94, 111, 87, 187, 229, 246, 253, 127, 192, 96, 112, 88, 60, 38, 23, 13, 135, 196, 98, 113, 88, 188, 102, 55, 29, 143, 200, 100, 114, 89, 60, 166, 87, 45, 151, 204, 102, 115, 89, 188, 230, 119, 61, 159, 208, 104, 116, 90, 61, 38, 151, 77, 167, 212, 106, 117, 90, 189, 102, 183, 93, 175, 216, 108, 118, 91, 57, 228, 4,
    };
    const out = try lzw(std.testing.allocator, &strip);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(@as(usize, 539 * 15 * 2), out.len);
}

test "deflate (zlib) round-trip via std" {
    const flate = std.compress.flate;
    const original = "GeoTIFF deflate test payload " ** 8;
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try out.ensureUnusedCapacity(64);
    const window = try std.testing.allocator.alloc(u8, flate.max_window_len);
    defer std.testing.allocator.free(window);
    var comp = try flate.Compress.init(&out.writer, window, .zlib, .default);
    try comp.writer.writeAll(original);
    try comp.finish();
    const compressed = out.written();

    const restored = try inflateZlib(std.testing.allocator, compressed, &.{}, 0);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualSlices(u8, original, restored);
}
