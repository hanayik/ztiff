//! In-memory typed output buffers for decoded rasters.
//!
//! Mirrors the role of `arrayForType` / the JS TypedArray in geotiff.js. A
//! `TypedArray` is a tagged union over the concrete element types a TIFF sample
//! can take. Writes coerce from f64 with JS-like assignment semantics so the
//! decoder can treat every sample value uniformly as a number.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const TypedArray = union(enum) {
    u8s: []u8,
    i8s: []i8,
    u16s: []u16,
    i16s: []i16,
    u32s: []u32,
    i32s: []i32,
    f32s: []f32,
    f64s: []f64,

    pub fn len(self: TypedArray) usize {
        return switch (self) {
            inline else => |v| v.len,
        };
    }

    pub fn set(self: TypedArray, i: usize, value: f64) void {
        switch (self) {
            .u8s => |v| v[i] = jsToInt(u8, value),
            .i8s => |v| v[i] = jsToInt(i8, value),
            .u16s => |v| v[i] = jsToInt(u16, value),
            .i16s => |v| v[i] = jsToInt(i16, value),
            .u32s => |v| v[i] = jsToInt(u32, value),
            .i32s => |v| v[i] = jsToInt(i32, value),
            .f32s => |v| v[i] = @floatCast(value),
            .f64s => |v| v[i] = value,
        }
    }

    pub fn get(self: TypedArray, i: usize) f64 {
        return switch (self) {
            .f32s => |v| v[i],
            .f64s => |v| v[i],
            .i8s => |v| @floatFromInt(v[i]),
            .i16s => |v| @floatFromInt(v[i]),
            .i32s => |v| @floatFromInt(v[i]),
            inline .u8s, .u16s, .u32s => |v| @floatFromInt(v[i]),
        };
    }

    pub fn fill(self: TypedArray, value: f64) void {
        for (0..self.len()) |i| self.set(i, value);
    }

    /// Returns the raw bytes backing the array (native endianness).
    pub fn bytes(self: TypedArray) []u8 {
        return switch (self) {
            inline else => |v| std.mem.sliceAsBytes(v),
        };
    }
};

/// JS `TypedArray` assignment coercion: ToInteger (truncate toward zero) then
/// wrap into the target integer width.
fn jsToInt(comptime T: type, value: f64) T {
    if (std.math.isNan(value)) return 0;
    const truncated = @trunc(value);
    // Wrap via the two's-complement bit pattern of an i64, then mask.
    const as_i64: i64 = blk: {
        if (truncated >= 9.223372036854776e18) break :blk std.math.maxInt(i64);
        if (truncated <= -9.223372036854776e18) break :blk std.math.minInt(i64);
        break :blk @intFromFloat(truncated);
    };
    const bits = @typeInfo(T).int.bits;
    const Unsigned = std.meta.Int(.unsigned, bits);
    const masked: Unsigned = @truncate(@as(u64, @bitCast(as_i64)));
    return @bitCast(masked);
}

/// Allocate a typed array of `n` elements for the given TIFF sample format and
/// bit depth. Mirrors `arrayForType` in geotiffimage.js.
pub fn alloc(allocator: Allocator, format: u16, bits_per_sample: u32, n: usize) !TypedArray {
    switch (format) {
        1 => { // unsigned integer
            if (bits_per_sample <= 8) return .{ .u8s = try allocator.alloc(u8, n) };
            if (bits_per_sample <= 16) return .{ .u16s = try allocator.alloc(u16, n) };
            if (bits_per_sample <= 32) return .{ .u32s = try allocator.alloc(u32, n) };
        },
        2 => { // signed integer
            if (bits_per_sample == 8) return .{ .i8s = try allocator.alloc(i8, n) };
            if (bits_per_sample == 16) return .{ .i16s = try allocator.alloc(i16, n) };
            if (bits_per_sample == 32) return .{ .i32s = try allocator.alloc(i32, n) };
        },
        3 => { // floating point
            switch (bits_per_sample) {
                16, 32 => return .{ .f32s = try allocator.alloc(f32, n) },
                64 => return .{ .f64s = try allocator.alloc(f64, n) },
                else => {},
            }
        },
        else => {},
    }
    return error.UnsupportedDataFormat;
}

test "jsToInt wraparound matches JS Uint8Array" {
    try std.testing.expectEqual(@as(u8, 255), jsToInt(u8, 255.7));
    try std.testing.expectEqual(@as(u8, 0), jsToInt(u8, 256.0));
    try std.testing.expectEqual(@as(u8, 1), jsToInt(u8, 257.9));
    try std.testing.expectEqual(@as(i8, -1), jsToInt(i8, 255.0));
}

test "typed array set/get f32" {
    const a = try alloc(std.testing.allocator, 3, 32, 4);
    defer std.testing.allocator.free(a.f32s);
    a.set(0, 1.5);
    try std.testing.expectEqual(@as(f64, 1.5), a.get(0));
}
