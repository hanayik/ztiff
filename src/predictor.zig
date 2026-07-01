//! TIFF prediction reversal (horizontal differencing & floating-point).
//!
//! Port of `predictor.js`. Operates in place on a mutable decoded block.
//! Predictor 2 (horizontal) supports 8/16/32-bit integer samples; predictor 3
//! is the floating-point variant. All samples must share the same bit depth and
//! be a multiple of 8 bits, matching geotiff.js.

const std = @import("std");
const Allocator = std.mem.Allocator;

fn decodeRowAcc(comptime T: type, row: []T, stride: usize) void {
    if (row.len <= stride) return;
    var offset: usize = 0;
    var length = row.len - stride;
    while (true) {
        var i: usize = stride;
        while (i > 0) : (i -= 1) {
            row[offset + stride] = row[offset + stride] +% row[offset];
            offset += 1;
        }
        if (length <= stride) break;
        length -= stride;
    }
}

fn decodeRowFloatingPoint(alloc: Allocator, row: []u8, stride: usize, bytes_per_sample: usize) !void {
    var index: usize = 0;
    var count = row.len;
    const wc = count / bytes_per_sample;

    while (count > stride) {
        var i: usize = stride;
        while (i > 0) : (i -= 1) {
            row[index + stride] = row[index + stride] +% row[index];
            index += 1;
        }
        count -= stride;
    }

    const copy = try alloc.dupe(u8, row);
    defer alloc.free(copy);
    for (0..wc) |i| {
        for (0..bytes_per_sample) |b| {
            row[bytes_per_sample * i + b] = copy[(bytes_per_sample - b - 1) * wc + i];
        }
    }
}

/// Reverse the predictor in place over `block`. `bits_per_sample` lists the bit
/// depth of every sample; `planar_configuration` selects the stride.
pub fn applyPredictor(
    alloc: Allocator,
    block: []u8,
    predictor: u32,
    width: usize,
    height: usize,
    bits_per_sample: []const u32,
    planar_configuration: u32,
    little_endian: bool,
) !void {
    if (predictor == 0 or predictor == 1) return;

    for (bits_per_sample) |bps| {
        if (bps % 8 != 0) return error.PredictorBitsNotByteAligned;
        if (bps != bits_per_sample[0]) return error.PredictorMixedSampleSizes;
    }

    const bytes_per_sample = bits_per_sample[0] / 8;
    const stride: usize = if (planar_configuration == 2) 1 else bits_per_sample.len;
    const row_bytes = stride * width * bytes_per_sample;

    for (0..height) |i| {
        if (i * row_bytes >= block.len) break;
        const row = block[i * row_bytes .. i * row_bytes + row_bytes];

        if (predictor == 2) {
            switch (bits_per_sample[0]) {
                8 => decodeRowAcc(u8, row, stride),
                16 => {
                    // Reinterpret the row as native-endian u16 values, run the
                    // accumulation, then write back respecting endianness.
                    try accMultiByte(alloc, u16, row, stride, little_endian);
                },
                32 => {
                    try accMultiByte(alloc, u32, row, stride, little_endian);
                },
                else => return error.PredictorUnsupportedBits,
            }
        } else if (predictor == 3) {
            try decodeRowFloatingPoint(alloc, row, stride, bytes_per_sample);
        }
    }
}

/// Horizontal accumulation for >8-bit integer samples. geotiff.js constructs a
/// typed array view (native/platform endianness) over the buffer; here we
/// decode each element with the file's endianness, accumulate, and re-encode.
fn accMultiByte(alloc: Allocator, comptime T: type, row: []u8, stride: usize, little_endian: bool) !void {
    const n = row.len / @sizeOf(T);
    const tmp = try alloc.alloc(T, n);
    defer alloc.free(tmp);
    const endian: std.builtin.Endian = if (little_endian) .little else .big;
    for (0..n) |k| {
        tmp[k] = std.mem.readInt(T, row[k * @sizeOf(T) ..][0..@sizeOf(T)], endian);
    }
    decodeRowAcc(T, tmp, stride);
    for (0..n) |k| {
        std.mem.writeInt(T, row[k * @sizeOf(T) ..][0..@sizeOf(T)], tmp[k], endian);
    }
}

test "horizontal predictor 8-bit, single sample" {
    // deltas: 10, +5, +5, +5 -> 10,15,20,25
    var block = [_]u8{ 10, 5, 5, 5 };
    try applyPredictor(std.testing.allocator, &block, 2, 4, 1, &[_]u32{8}, 1, true);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 10, 15, 20, 25 }, &block);
}

test "horizontal predictor 8-bit, 3 samples (RGB)" {
    // width=2, 3 samples; row = [r0 g0 b0 dr dg db]
    var block = [_]u8{ 100, 50, 25, 5, 6, 7 };
    try applyPredictor(std.testing.allocator, &block, 2, 2, 1, &[_]u32{ 8, 8, 8 }, 1, true);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 100, 50, 25, 105, 56, 32 }, &block);
}
