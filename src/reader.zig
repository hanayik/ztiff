//! Endian-aware reads over a (possibly windowed) byte buffer.
//!
//! Combines the roles of `dataslice.js` and `dataview64.js` from geotiff.js.
//! A `Reader` is a view of the file bytes in `[base, base+bytes.len)`; all
//! `*At` accessors take *absolute file offsets* and translate them relative to
//! `base`. For the classic whole-file-in-memory case `base == 0` and the view
//! spans the entire file; for streaming, a `Reader` wraps a single fetched
//! slice (mirroring geotiff.js's `DataSlice.sliceOffset`).
//!
//! All functions are pure reads; the `Reader` itself is an immutable view.

const std = @import("std");

pub const Reader = struct {
    bytes: []const u8,
    little_endian: bool,
    big_tiff: bool,
    /// Absolute file offset of `bytes[0]`.
    base: u64 = 0,

    pub fn init(bytes: []const u8, little_endian: bool, big_tiff: bool) Reader {
        return .{ .bytes = bytes, .little_endian = little_endian, .big_tiff = big_tiff, .base = 0 };
    }

    /// A view whose first byte is at absolute file offset `base`.
    pub fn initSlice(bytes: []const u8, base: u64, little_endian: bool, big_tiff: bool) Reader {
        return .{ .bytes = bytes, .little_endian = little_endian, .big_tiff = big_tiff, .base = base };
    }

    /// Whether `[offset, offset+len)` (absolute) is fully within this view.
    /// Mirrors `DataSlice.covers`.
    pub fn covers(self: Reader, offset: u64, len: u64) bool {
        return offset >= self.base and offset + len <= self.base + self.bytes.len;
    }

    fn slice(self: Reader, offset: u64, comptime n: usize) [n]u8 {
        var buf: [n]u8 = undefined;
        const o: usize = @intCast(offset - self.base);
        @memcpy(buf[0..], self.bytes[o .. o + n]);
        return buf;
    }

    pub fn u8At(self: Reader, offset: u64) u8 {
        return self.bytes[@intCast(offset - self.base)];
    }

    pub fn i8At(self: Reader, offset: u64) i8 {
        return @bitCast(self.bytes[@intCast(offset - self.base)]);
    }

    pub fn u16At(self: Reader, offset: u64) u16 {
        const b = self.slice(offset, 2);
        return if (self.little_endian)
            std.mem.readInt(u16, &b, .little)
        else
            std.mem.readInt(u16, &b, .big);
    }

    pub fn i16At(self: Reader, offset: u64) i16 {
        return @bitCast(self.u16At(offset));
    }

    pub fn u32At(self: Reader, offset: u64) u32 {
        const b = self.slice(offset, 4);
        return if (self.little_endian)
            std.mem.readInt(u32, &b, .little)
        else
            std.mem.readInt(u32, &b, .big);
    }

    pub fn i32At(self: Reader, offset: u64) i32 {
        return @bitCast(self.u32At(offset));
    }

    pub fn u64At(self: Reader, offset: u64) u64 {
        const b = self.slice(offset, 8);
        return if (self.little_endian)
            std.mem.readInt(u64, &b, .little)
        else
            std.mem.readInt(u64, &b, .big);
    }

    pub fn i64At(self: Reader, offset: u64) i64 {
        return @bitCast(self.u64At(offset));
    }

    pub fn f32At(self: Reader, offset: u64) f32 {
        return @bitCast(self.u32At(offset));
    }

    pub fn f64At(self: Reader, offset: u64) f64 {
        return @bitCast(self.u64At(offset));
    }

    /// Read a pointer-sized offset (4 bytes for classic TIFF, 8 for BigTIFF).
    pub fn offsetAt(self: Reader, offset: u64) u64 {
        return if (self.big_tiff) self.u64At(offset) else self.u32At(offset);
    }
};

test "little vs big endian reads" {
    const data = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08 };
    const le = Reader.init(&data, true, false);
    const be = Reader.init(&data, false, false);
    try std.testing.expectEqual(@as(u16, 0x0201), le.u16At(0));
    try std.testing.expectEqual(@as(u16, 0x0102), be.u16At(0));
    try std.testing.expectEqual(@as(u32, 0x04030201), le.u32At(0));
    try std.testing.expectEqual(@as(u32, 0x01020304), be.u32At(0));
    try std.testing.expectEqual(@as(u64, 0x0807060504030201), le.u64At(0));
}

test "windowed reader translates absolute offsets" {
    const data = [_]u8{ 0xAA, 0xBB, 0x01, 0x02 };
    // This buffer represents file bytes [100, 104).
    const r = Reader.initSlice(&data, 100, true, false);
    try std.testing.expect(r.covers(100, 4));
    try std.testing.expect(!r.covers(100, 5));
    try std.testing.expect(!r.covers(99, 1));
    try std.testing.expectEqual(@as(u16, 0x0201), r.u16At(102));
}
