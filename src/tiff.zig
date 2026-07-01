//! Top-level GeoTIFF container: header parsing, IFD chain, and geo helpers.
//!
//! Port of the reading parts of `geotiff.js`. A `GeoTIFF` owns an arena that
//! backs every decoded IFD value; freeing it (`deinit`) releases all metadata.
//! Raster decoding allocates its outputs from a caller-supplied allocator so
//! the caller controls their lifetime.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = @import("reader.zig").Reader;
const ifd_mod = @import("ifd.zig");
const Ifd = ifd_mod.Ifd;
const image_mod = @import("image.zig");
const Image = image_mod.Image;
const globals = @import("globals.zig");
const source_mod = @import("source.zig");
const Source = source_mod.Source;
const MemorySource = source_mod.MemorySource;

pub const GeoTIFF = struct {
    arena: std.heap.ArenaAllocator,
    source: Source,
    little_endian: bool,
    big_tiff: bool,
    first_ifd_offset: u64,
    ifds: []Ifd,

    /// Parse a complete (Geo)TIFF from an in-memory buffer. The `bytes` slice
    /// must outlive the returned `GeoTIFF`. Convenience wrapper over
    /// `fromSource` using a zero-copy `MemorySource`.
    pub fn fromBytes(gpa: Allocator, bytes: []const u8) !GeoTIFF {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        // The MemorySource must outlive the GeoTIFF; keep it in the arena.
        const ms = try arena.allocator().create(MemorySource);
        ms.* = MemorySource.init(bytes);
        return fromSourceArena(arena, ms.source());
    }

    /// Parse a (Geo)TIFF from an arbitrary byte `source`, fetching only the
    /// header + IFD chain (and any external tag values) on demand. The `source`
    /// (and whatever backs it) must outlive the returned `GeoTIFF`. Raster
    /// tile/strip bytes are fetched lazily by `Image.readRasters`.
    ///
    /// For streaming sources that cannot yet satisfy a range, this returns
    /// `error.OutOfBounds`; the host should make the missing range available
    /// (see `Source`) and call `fromSource` again.
    pub fn fromSource(gpa: Allocator, source: Source) !GeoTIFF {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        return fromSourceArena(arena, source);
    }

    fn fromSourceArena(arena_in: std.heap.ArenaAllocator, source: Source) !GeoTIFF {
        var arena = arena_in;
        errdefer arena.deinit();
        const a = arena.allocator();

        // Header: 8 bytes (classic) is enough to read the BOM, magic and the
        // first IFD offset; BigTIFF needs 16.
        var header: [16]u8 = undefined;
        try source.read(0, header[0..8]);

        const bom = (@as(u16, header[0]) << 8) | header[1];
        const little_endian = switch (bom) {
            0x4949 => true,
            0x4D4D => false,
            else => return error.InvalidByteOrder,
        };

        var hr = Reader.init(header[0..8], little_endian, false);
        const magic = hr.u16At(2);
        var big_tiff = false;
        if (magic == 42) {
            big_tiff = false;
        } else if (magic == 43) {
            big_tiff = true;
            const offset_byte_size = hr.u16At(4);
            if (offset_byte_size != 8) return error.UnsupportedOffsetSize;
            try source.read(0, header[0..16]);
        } else {
            return error.InvalidMagicNumber;
        }

        const rdr = Reader.init(header[0 .. if (big_tiff) @as(usize, 16) else 8], little_endian, big_tiff);
        const first_ifd_offset: u64 = if (big_tiff)
            rdr.u64At(8)
        else
            rdr.u32At(4);

        // Walk the IFD chain, fetching each directory (and external values) on
        // demand through `source`.
        var ifd_list = std.ArrayList(Ifd).empty;
        var offset = first_ifd_offset;
        while (offset != 0) {
            const parsed = try ifd_mod.parseIfdAt(a, source, little_endian, big_tiff, offset);
            try ifd_list.append(a, parsed);
            offset = parsed.next_offset;
        }

        return .{
            .arena = arena,
            .source = source,
            .little_endian = little_endian,
            .big_tiff = big_tiff,
            .first_ifd_offset = first_ifd_offset,
            .ifds = try ifd_list.toOwnedSlice(a),
        };
    }

    pub fn deinit(self: *GeoTIFF) void {
        self.arena.deinit();
    }

    pub fn imageCount(self: *const GeoTIFF) usize {
        return self.ifds.len;
    }

    /// Get the n-th sub-file image. The returned `Image` borrows from `self`.
    pub fn getImage(self: *GeoTIFF, index: usize) !Image {
        if (index >= self.ifds.len) return error.NoImageAtIndex;
        return Image.init(
            self.arena.allocator(),
            self.source,
            self.little_endian,
            self.big_tiff,
            &self.ifds[index],
        );
    }
};

// --- Geo helpers (operate on an Image) --------------------------------------

pub const TiePoint = struct { i: f64, j: f64, k: f64, x: f64, y: f64, z: f64 };

/// Origin as [x, y, z]. Errors if the image lacks an affine transform.
pub fn getOrigin(image: Image) ![3]f64 {
    if (image.ifd.getByName("ModelTiepoint")) |tp| {
        if (tp.len() == 6) {
            return .{ tp.floatAt(3), tp.floatAt(4), tp.floatAt(5) };
        }
    }
    if (image.ifd.getByName("ModelTransformation")) |mt| {
        return .{ mt.floatAt(3), mt.floatAt(7), mt.floatAt(11) };
    }
    return error.NoAffineTransformation;
}

/// Resolution as [x, y, z]. Errors if the image lacks an affine transform.
pub fn getResolution(image: Image) ![3]f64 {
    if (image.ifd.getByName("ModelPixelScale")) |ps| {
        return .{ ps.floatAt(0), -ps.floatAt(1), ps.floatAt(2) };
    }
    if (image.ifd.getByName("ModelTransformation")) |mt| {
        if (mt.floatAt(1) == 0 and mt.floatAt(4) == 0) {
            return .{ mt.floatAt(0), -mt.floatAt(5), mt.floatAt(10) };
        }
        return .{
            @sqrt(mt.floatAt(0) * mt.floatAt(0) + mt.floatAt(4) * mt.floatAt(4)),
            -@sqrt(mt.floatAt(1) * mt.floatAt(1) + mt.floatAt(5) * mt.floatAt(5)),
            mt.floatAt(10),
        };
    }
    return error.NoAffineTransformation;
}

/// Bounding box [minX, minY, maxX, maxY].
pub fn getBoundingBox(image: Image) ![4]f64 {
    const h: f64 = @floatFromInt(image.height());
    const w: f64 = @floatFromInt(image.width());

    if (image.ifd.getByName("ModelTransformation")) |mt| {
        const a = mt.floatAt(0);
        const b = mt.floatAt(1);
        const d = mt.floatAt(3);
        const e = mt.floatAt(4);
        const f = mt.floatAt(5);
        const hh = mt.floatAt(7);

        const corners = [4][2]f64{ .{ 0, 0 }, .{ 0, h }, .{ w, 0 }, .{ w, h } };
        var min_x = std.math.inf(f64);
        var min_y = std.math.inf(f64);
        var max_x = -std.math.inf(f64);
        var max_y = -std.math.inf(f64);
        for (corners) |c| {
            const px = d + a * c[0] + b * c[1];
            const py = hh + e * c[0] + f * c[1];
            min_x = @min(min_x, px);
            min_y = @min(min_y, py);
            max_x = @max(max_x, px);
            max_y = @max(max_y, py);
        }
        return .{ min_x, min_y, max_x, max_y };
    }

    const origin = try getOrigin(image);
    const res = try getResolution(image);
    const x1 = origin[0];
    const y1 = origin[1];
    const x2 = x1 + res[0] * w;
    const y2 = y1 + res[1] * h;
    return .{ @min(x1, x2), @min(y1, y2), @max(x1, x2), @max(y1, y2) };
}

/// Parse the GeoKeyDirectory into (key-name, value) pairs. The value is the
/// raw integer offset/value as stored (location resolution is left to the
/// caller for ASCII/double params). Returns the number of keys written.
pub const GeoKeyEntry = struct { name: []const u8, value: i64 };

pub fn getTiePoints(image: Image, alloc: Allocator) ![]TiePoint {
    const tp = image.ifd.getByName("ModelTiepoint") orelse return &.{};
    const n = tp.len() / 6;
    const out = try alloc.alloc(TiePoint, n);
    for (0..n) |i| {
        out[i] = .{
            .i = tp.floatAt(i * 6),
            .j = tp.floatAt(i * 6 + 1),
            .k = tp.floatAt(i * 6 + 2),
            .x = tp.floatAt(i * 6 + 3),
            .y = tp.floatAt(i * 6 + 4),
            .z = tp.floatAt(i * 6 + 5),
        };
    }
    return out;
}
