//! Image File Directory (IFD) parsing and the tag value model.
//!
//! Mirrors `imagefiledirectory.js` / `parseFileDirectoryAt`. Parsing is
//! source-driven: the directory block is fetched through a `Source`, and each
//! external tag value is read from that block when it covers the range or
//! fetched as a dedicated slice otherwise. Every tag value is decoded eagerly
//! into a typed slice allocated from a caller-supplied (arena) allocator. The
//! parser is a faithful port, including the inline-vs-external value encoding
//! rule and BigTIFF entry sizing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const globals = @import("globals.zig");
const FieldType = globals.FieldType;
const Reader = @import("reader.zig").Reader;
const source_mod = @import("source.zig");
const Source = source_mod.Source;

/// A decoded tag value, kept in its natural typed representation.
pub const Value = union(enum) {
    ascii: []const u8,
    u8s: []u8,
    i8s: []i8,
    u16s: []u16,
    i16s: []i16,
    u32s: []u32,
    i32s: []i32,
    u64s: []u64,
    i64s: []i64,
    f32s: []f32,
    f64s: []f64,

    /// Number of scalar elements (for ASCII: number of bytes).
    pub fn len(self: Value) usize {
        return switch (self) {
            .ascii => |v| v.len,
            inline else => |v| v.len,
        };
    }

    /// Coerce element `i` to f64. Useful for geo math where the source type
    /// varies (doubles, rationals, etc.).
    pub fn floatAt(self: Value, i: usize) f64 {
        return switch (self) {
            .ascii => |v| @floatFromInt(v[i]),
            .f32s => |v| v[i],
            .f64s => |v| v[i],
            .i8s => |v| @floatFromInt(v[i]),
            .i16s => |v| @floatFromInt(v[i]),
            .i32s => |v| @floatFromInt(v[i]),
            .i64s => |v| @floatFromInt(v[i]),
            inline .u8s, .u16s, .u32s, .u64s => |v| @floatFromInt(v[i]),
        };
    }

    /// Coerce element `i` to i64.
    pub fn intAt(self: Value, i: usize) i64 {
        return switch (self) {
            .ascii => |v| @intCast(v[i]),
            .f32s => |v| @intFromFloat(v[i]),
            .f64s => |v| @intFromFloat(v[i]),
            .i8s => |v| v[i],
            .i16s => |v| v[i],
            .i32s => |v| v[i],
            .i64s => |v| v[i],
            .u8s => |v| v[i],
            .u16s => |v| v[i],
            .u32s => |v| v[i],
            .u64s => |v| @intCast(v[i]),
        };
    }

    /// First element coerced to i64 (geotiff.js `getValue` returns scalar when
    /// count==1).
    pub fn int(self: Value) i64 {
        return self.intAt(0);
    }

    pub fn float(self: Value) f64 {
        return self.floatAt(0);
    }
};

pub const Entry = struct {
    tag: u16,
    type: FieldType,
    value: Value,
};

pub const Ifd = struct {
    entries: []Entry,
    next_offset: u64,

    pub fn get(self: Ifd, tag: u16) ?Value {
        for (self.entries) |e| {
            if (e.tag == tag) return e.value;
        }
        return null;
    }

    pub fn getByName(self: Ifd, name: []const u8) ?Value {
        const tag = globals.tagByName(name) orelse return null;
        return self.get(tag);
    }

    pub fn has(self: Ifd, tag: u16) bool {
        return self.get(tag) != null;
    }

    pub fn hasName(self: Ifd, name: []const u8) bool {
        const tag = globals.tagByName(name) orelse return false;
        return self.has(tag);
    }
};

/// Allocate and decode `count` values of `field_type` starting at absolute byte
/// `offset` in the reader. RATIONAL/SRATIONAL store numerator/denominator pairs
/// as a flat array of length `count*2`.
fn readValues(arena: Allocator, reader: Reader, field_type: FieldType, count: usize, offset: u64) !Value {
    const fts = field_type.size();
    switch (field_type) {
        .byte, .undefined => {
            const out = try arena.alloc(u8, count);
            for (0..count) |i| out[i] = reader.u8At(offset + i);
            return .{ .u8s = out };
        },
        .ascii => {
            const out = try arena.alloc(u8, count);
            for (0..count) |i| out[i] = reader.u8At(offset + i);
            // geotiff.js decodes as UTF-8; we keep raw bytes (incl. trailing NUL).
            return .{ .ascii = out };
        },
        .sbyte => {
            const out = try arena.alloc(i8, count);
            for (0..count) |i| out[i] = reader.i8At(offset + i);
            return .{ .i8s = out };
        },
        .short => {
            const out = try arena.alloc(u16, count);
            for (0..count) |i| out[i] = reader.u16At(offset + i * fts);
            return .{ .u16s = out };
        },
        .sshort => {
            const out = try arena.alloc(i16, count);
            for (0..count) |i| out[i] = reader.i16At(offset + i * fts);
            return .{ .i16s = out };
        },
        .long, .ifd => {
            const out = try arena.alloc(u32, count);
            for (0..count) |i| out[i] = reader.u32At(offset + i * fts);
            return .{ .u32s = out };
        },
        .slong => {
            const out = try arena.alloc(i32, count);
            for (0..count) |i| out[i] = reader.i32At(offset + i * fts);
            return .{ .i32s = out };
        },
        .long8, .ifd8 => {
            const out = try arena.alloc(u64, count);
            for (0..count) |i| out[i] = reader.u64At(offset + i * fts);
            return .{ .u64s = out };
        },
        .slong8 => {
            const out = try arena.alloc(i64, count);
            for (0..count) |i| out[i] = reader.i64At(offset + i * fts);
            return .{ .i64s = out };
        },
        .rational => {
            const out = try arena.alloc(u32, count * 2);
            for (0..count) |i| {
                out[i * 2] = reader.u32At(offset + i * fts);
                out[i * 2 + 1] = reader.u32At(offset + i * fts + 4);
            }
            return .{ .u32s = out };
        },
        .srational => {
            const out = try arena.alloc(i32, count * 2);
            for (0..count) |i| {
                out[i * 2] = reader.i32At(offset + i * fts);
                out[i * 2 + 1] = reader.i32At(offset + i * fts + 4);
            }
            return .{ .i32s = out };
        },
        .float => {
            const out = try arena.alloc(f32, count);
            for (0..count) |i| out[i] = reader.f32At(offset + i * fts);
            return .{ .f32s = out };
        },
        .double => {
            const out = try arena.alloc(f64, count);
            for (0..count) |i| out[i] = reader.f64At(offset + i * fts);
            return .{ .f64s = out };
        },
        else => return error.InvalidFieldType,
    }
}

/// Fetch `[offset, offset+len)` from `source` and wrap it in a `Reader` whose
/// absolute base is `offset`. Zero-copy when the source can peek; otherwise the
/// bytes are copied into `arena`. A `error.OutOfBounds` here propagates up so a
/// streaming host can fetch the missing range and retry the whole parse.
fn sliceReader(
    arena: Allocator,
    source: Source,
    little_endian: bool,
    big_tiff: bool,
    offset: u64,
    len: usize,
) !Reader {
    var owned = false;
    const buf = try source.fetch(arena, offset, len, &owned);
    return Reader.initSlice(buf, offset, little_endian, big_tiff);
}

/// Parse the IFD located at absolute byte `offset`, fetching only the ranges it
/// needs from `source`. Faithful port of geotiff.js `parseFileDirectoryAt`:
/// fetch the directory block, then resolve each external tag value from that
/// block when it covers the range, else fetch a dedicated slice.
pub fn parseIfdAt(
    arena: Allocator,
    source: Source,
    little_endian: bool,
    big_tiff: bool,
    offset: u64,
) !Ifd {
    const entry_size: u64 = if (big_tiff) 20 else 12;
    const offset_size: u64 = if (big_tiff) 8 else 2;
    const next_ptr_size: u64 = if (big_tiff) 8 else 4;

    // Read the entry-count field first (2 or 8 bytes).
    const count_rdr = try sliceReader(arena, source, little_endian, big_tiff, offset, @intCast(offset_size));
    const num_entries: u64 = if (big_tiff)
        count_rdr.u64At(offset)
    else
        count_rdr.u16At(offset);

    // Fetch the whole directory: count + entries + next-IFD pointer.
    const dir_size: u64 = offset_size + entry_size * num_entries + next_ptr_size;
    const reader = try sliceReader(arena, source, little_endian, big_tiff, offset, @intCast(dir_size));

    var entries = try std.ArrayList(Entry).initCapacity(arena, @intCast(num_entries));

    var i: u64 = offset + offset_size;
    var c: u64 = 0;
    while (c < num_entries) : ({
        i += entry_size;
        c += 1;
    }) {
        const field_tag = reader.u16At(i);
        const field_type: FieldType = @enumFromInt(reader.u16At(i + 2));
        const type_count: u64 = if (big_tiff)
            reader.u64At(i + 4)
        else
            reader.u32At(i + 4);

        const fts = field_type.size();
        if (fts == 0) continue; // unknown field type: skip, like a tolerant reader

        const value_offset = i + (if (big_tiff) @as(u64, 12) else 8);
        const inline_cap: u64 = if (big_tiff) 8 else 4;

        var value: Value = undefined;
        if (fts * type_count <= inline_cap) {
            value = try readValues(arena, reader, field_type, @intCast(type_count), value_offset);
        } else {
            const actual_offset = reader.offsetAt(value_offset);
            const length = fts * type_count;
            if (reader.covers(actual_offset, length)) {
                value = try readValues(arena, reader, field_type, @intCast(type_count), actual_offset);
            } else {
                // External value range not in the directory slice: fetch it.
                const vrdr = try sliceReader(arena, source, little_endian, big_tiff, actual_offset, @intCast(length));
                value = try readValues(arena, vrdr, field_type, @intCast(type_count), actual_offset);
            }
        }
        try entries.append(arena, .{ .tag = field_tag, .type = field_type, .value = value });
    }

    const next_offset = reader.offsetAt(offset + offset_size + entry_size * num_entries);

    return .{ .entries = try entries.toOwnedSlice(arena), .next_offset = next_offset };
}
