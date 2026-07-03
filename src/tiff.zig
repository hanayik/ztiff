//! Top-level TIFF container: header parsing and the IFD chain.
//!
//! Port of the reading parts of `geotiff.js`. A `Tiff` owns an arena that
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

pub const Tiff = struct {
    arena: std.heap.ArenaAllocator,
    source: Source,
    little_endian: bool,
    big_tiff: bool,
    first_ifd_offset: u64,
    ifds: []Ifd,

    /// Parse a complete TIFF from an in-memory buffer. The `bytes` slice
    /// must outlive the returned `Tiff`. Convenience wrapper over
    /// `fromSource` using a zero-copy `MemorySource`.
    pub fn fromBytes(gpa: Allocator, bytes: []const u8) !Tiff {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        // The MemorySource must outlive the Tiff; keep it in the arena.
        const ms = try arena.allocator().create(MemorySource);
        ms.* = MemorySource.init(bytes);
        return fromSourceArena(arena, ms.source());
    }

    /// Parse a TIFF from an arbitrary byte `source`, fetching only the
    /// header + IFD chain (and any external tag values) on demand. The `source`
    /// (and whatever backs it) must outlive the returned `Tiff`. Raster
    /// tile/strip bytes are fetched lazily by `Image.readRasters`.
    ///
    /// For streaming sources that cannot yet satisfy a range, this returns
    /// `error.OutOfBounds`; the host should make the missing range available
    /// (see `Source`) and call `fromSource` again.
    pub fn fromSource(gpa: Allocator, source: Source) !Tiff {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        return fromSourceArena(arena, source);
    }

    fn fromSourceArena(arena_in: std.heap.ArenaAllocator, source: Source) !Tiff {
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

    pub fn deinit(self: *Tiff) void {
        self.arena.deinit();
    }

    pub fn imageCount(self: *const Tiff) usize {
        return self.ifds.len;
    }

    /// Get the n-th sub-file image. The returned `Image` borrows from `self`.
    pub fn getImage(self: *Tiff, index: usize) !Image {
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
