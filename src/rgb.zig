//! Colorspace -> RGB conversions. Port of `rgb.ts`. All functions take an
//! interleaved source raster and return a freshly allocated interleaved RGB
//! (u8, 3 channels) buffer. Pure functions, no shared state.

const std = @import("std");
const Allocator = std.mem.Allocator;

fn clampU8(v: f64) u8 {
    // Matches JS `Uint8ClampedArray` assignment: round to nearest, then clamp.
    const r = @round(v);
    if (r <= 0) return 0;
    if (r >= 255) return 255;
    return @intFromFloat(r);
}

/// Truncate toward zero into u8 with JS-`Uint8Array` wraparound semantics
/// (geotiff.js relies on implicit ToUint8 on assignment).
fn toU8(v: f64) u8 {
    // JS Uint8Array assignment: ToInteger then & 0xff
    const i: i64 = @intFromFloat(@trunc(v));
    return @intCast(@as(u64, @bitCast(i)) & 0xff);
}

pub fn fromWhiteIsZero(alloc: Allocator, raster: []const f64, max: f64) ![]u8 {
    const out = try alloc.alloc(u8, raster.len * 3);
    var j: usize = 0;
    for (raster) |px| {
        const value = toU8(256.0 - (px / max) * 256.0);
        out[j] = value;
        out[j + 1] = value;
        out[j + 2] = value;
        j += 3;
    }
    return out;
}

pub fn fromBlackIsZero(alloc: Allocator, raster: []const f64, max: f64) ![]u8 {
    const out = try alloc.alloc(u8, raster.len * 3);
    var j: usize = 0;
    for (raster) |px| {
        const value = toU8((px / max) * 256.0);
        out[j] = value;
        out[j + 1] = value;
        out[j + 2] = value;
        j += 3;
    }
    return out;
}

/// `color_map` is the TIFF ColorMap (3 contiguous channels of u16).
pub fn fromPalette(alloc: Allocator, raster: []const f64, color_map: []const u16) ![]u8 {
    const out = try alloc.alloc(u8, raster.len * 3);
    const green_offset = color_map.len / 3;
    const blue_offset = (color_map.len / 3) * 2;
    var j: usize = 0;
    for (raster) |px| {
        const map_index: usize = @intFromFloat(px);
        out[j] = toU8((@as(f64, @floatFromInt(color_map[map_index])) / 65536.0) * 256.0);
        out[j + 1] = toU8((@as(f64, @floatFromInt(color_map[map_index + green_offset])) / 65536.0) * 256.0);
        out[j + 2] = toU8((@as(f64, @floatFromInt(color_map[map_index + blue_offset])) / 65536.0) * 256.0);
        j += 3;
    }
    return out;
}

pub fn fromCMYK(alloc: Allocator, raster: []const f64) ![]u8 {
    const out = try alloc.alloc(u8, (raster.len / 4) * 3);
    var i: usize = 0;
    var j: usize = 0;
    while (i + 3 < raster.len) : ({
        i += 4;
        j += 3;
    }) {
        const c = raster[i];
        const m = raster[i + 1];
        const y = raster[i + 2];
        const k = raster[i + 3];
        out[j] = toU8(255.0 * ((255.0 - c) / 256.0) * ((255.0 - k) / 256.0));
        out[j + 1] = toU8(255.0 * ((255.0 - m) / 256.0) * ((255.0 - k) / 256.0));
        out[j + 2] = toU8(255.0 * ((255.0 - y) / 256.0) * ((255.0 - k) / 256.0));
    }
    return out;
}

pub fn fromYCbCr(alloc: Allocator, raster: []const f64) ![]u8 {
    const out = try alloc.alloc(u8, (raster.len / 3) * 3);
    var i: usize = 0;
    var j: usize = 0;
    while (i + 2 < raster.len) : ({
        i += 3;
        j += 3;
    }) {
        const y = raster[i];
        const cb = raster[i + 1];
        const cr = raster[i + 2];
        // Uint8ClampedArray semantics in geotiff.js
        out[j] = clampU8(y + 1.402 * (cr - 0x80));
        out[j + 1] = clampU8(y - 0.34414 * (cb - 0x80) - 0.71414 * (cr - 0x80));
        out[j + 2] = clampU8(y + 1.772 * (cb - 0x80));
    }
    return out;
}

const Xn = 0.95047;
const Yn = 1.0;
const Zn = 1.08883;

pub fn fromCIELab(alloc: Allocator, raster: []const f64) ![]u8 {
    const out = try alloc.alloc(u8, (raster.len / 3) * 3);
    var i: usize = 0;
    var j: usize = 0;
    while (i + 2 < raster.len) : ({
        i += 3;
        j += 3;
    }) {
        const L = raster[i];
        const a_: f64 = @floatFromInt(@as(i8, @bitCast(@as(u8, @intFromFloat(raster[i + 1])))));
        const b_: f64 = @floatFromInt(@as(i8, @bitCast(@as(u8, @intFromFloat(raster[i + 2])))));

        var y = (L + 16.0) / 116.0;
        var x = a_ / 500.0 + y;
        var z = y - b_ / 200.0;

        x = Xn * (if (x * x * x > 0.008856) x * x * x else (x - 16.0 / 116.0) / 7.787);
        y = Yn * (if (y * y * y > 0.008856) y * y * y else (y - 16.0 / 116.0) / 7.787);
        z = Zn * (if (z * z * z > 0.008856) z * z * z else (z - 16.0 / 116.0) / 7.787);

        var r = x * 3.2406 + y * -1.5372 + z * -0.4986;
        var g = x * -0.9689 + y * 1.8758 + z * 0.0415;
        var b = x * 0.0557 + y * -0.204 + z * 1.057;

        r = if (r > 0.0031308) 1.055 * std.math.pow(f64, r, 1.0 / 2.4) - 0.055 else 12.92 * r;
        g = if (g > 0.0031308) 1.055 * std.math.pow(f64, g, 1.0 / 2.4) - 0.055 else 12.92 * g;
        b = if (b > 0.0031308) 1.055 * std.math.pow(f64, b, 1.0 / 2.4) - 0.055 else 12.92 * b;

        out[j] = toU8(@max(0.0, @min(1.0, r)) * 255.0);
        out[j + 1] = toU8(@max(0.0, @min(1.0, g)) * 255.0);
        out[j + 2] = toU8(@max(0.0, @min(1.0, b)) * 255.0);
    }
    return out;
}

test "fromBlackIsZero linear ramp" {
    const raster = [_]f64{ 0, 128, 255 };
    const out = try fromBlackIsZero(std.testing.allocator, &raster, 256);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(@as(u8, 0), out[0]);
    try std.testing.expectEqual(@as(u8, 128), out[3]);
    try std.testing.expectEqual(@as(u8, 255), out[6]);
}
