//! Endian-aware reads over an in-memory byte buffer.
//!
//! Combines the roles of `dataslice.js` and `dataview64.js` from geotiff.js.
//! Because the whole file lives in linear memory (the common case for the WASM
//! target), offsets are absolute into the backing buffer — there is no slice
//! windowing to track.
//!
//! All functions are pure reads; the `Reader` itself is an immutable view.

const std = @import("std");

pub const Reader = struct {
    bytes: []const u8,
    little_endian: bool,
    big_tiff: bool,

    pub fn init(bytes: []const u8, little_endian: bool, big_tiff: bool) Reader {
        return .{ .bytes = bytes, .little_endian = little_endian, .big_tiff = big_tiff };
    }

    fn slice(self: Reader, offset: u64, comptime n: usize) [n]u8 {
        var buf: [n]u8 = undefined;
        const o: usize = @intCast(offset);
        @memcpy(buf[0..], self.bytes[o .. o + n]);
        return buf;
    }

    pub fn u8At(self: Reader, offset: u64) u8 {
        return self.bytes[@intCast(offset)];
    }

    pub fn i8At(self: Reader, offset: u64) i8 {
        return @bitCast(self.bytes[@intCast(offset)]);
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
