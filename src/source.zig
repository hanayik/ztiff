//! Byte-range source abstraction.
//!
//! Historically zig-geotiff required the *entire* (Geo)TIFF to be resident in a
//! single `[]const u8`. That is fine for small files, but pathological for
//! whole-slide histopathology images and other gigapixel rasters where a tiled
//! viewer only ever wants a handful of tiles at a time.
//!
//! A `Source` decouples "where the bytes live" from "how we parse/decode them".
//! It is a tiny vtable with three operations:
//!
//!   * `read(offset, buf)` — fill `buf` fully from `[offset, offset+buf.len)`.
//!     Returns `error.OutOfBounds` when the range is not (yet) available; a
//!     streaming source records the missing range so the host can fetch it.
//!   * `peek(offset, len)` — return a zero-copy view when the range is fully
//!     resident (the in-memory fast path), else `null` (caller must `read`).
//!   * `size()` — total byte length if known.
//!
//! Two concrete sources ship here: `MemorySource` (whole buffer resident, the
//! backwards-compatible path, zero-copy peeks) and `SliceStore` (a set of
//! fetched ranges, used by the WASM streaming protocol). Native callers can
//! build a file-backed source out of `fileSource` in `filesource.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const SourceError = error{
    /// The requested range is not (yet) available from this source.
    OutOfBounds,
    /// The underlying transport failed (I/O error, short read, ...).
    ReadFailed,
    OutOfMemory,
};

pub const Source = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Fill `buf` from `[offset, offset+buf.len)`. Must fill completely.
        read: *const fn (ctx: *anyopaque, offset: u64, buf: []u8) SourceError!void,
        /// Zero-copy view when fully resident, else null.
        peek: *const fn (ctx: *anyopaque, offset: u64, len: usize) ?[]const u8,
        /// Total size in bytes, if known.
        size: *const fn (ctx: *anyopaque) ?u64,
    };

    pub fn read(self: Source, offset: u64, buf: []u8) SourceError!void {
        return self.vtable.read(self.ctx, offset, buf);
    }

    pub fn peek(self: Source, offset: u64, len: usize) ?[]const u8 {
        return self.vtable.peek(self.ctx, offset, len);
    }

    pub fn size(self: Source) ?u64 {
        return self.vtable.size(self.ctx);
    }

    /// Fetch `[offset, offset+len)` into a freshly allocated buffer. Prefers a
    /// zero-copy `peek`; only allocates + copies when the range is not resident
    /// contiguously. `owned` is set true when the caller must free the result.
    pub fn fetch(self: Source, alloc: Allocator, offset: u64, len: usize, owned: *bool) SourceError![]const u8 {
        if (self.peek(offset, len)) |view| {
            owned.* = false;
            return view;
        }
        const buf = try alloc.alloc(u8, len);
        errdefer alloc.free(buf);
        try self.read(offset, buf);
        owned.* = true;
        return buf;
    }
};

/// A source over one contiguous, fully-resident buffer (the classic
/// whole-file-in-memory case). Peeks are zero-copy.
pub const MemorySource = struct {
    bytes: []const u8,

    pub fn init(bytes: []const u8) MemorySource {
        return .{ .bytes = bytes };
    }

    pub fn source(self: *MemorySource) Source {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = Source.VTable{
        .read = readImpl,
        .peek = peekImpl,
        .size = sizeImpl,
    };

    fn readImpl(ctx: *anyopaque, offset: u64, buf: []u8) SourceError!void {
        const self: *MemorySource = @ptrCast(@alignCast(ctx));
        const start: usize = std.math.cast(usize, offset) orelse return error.OutOfBounds;
        const end = std.math.add(usize, start, buf.len) catch return error.OutOfBounds;
        if (end > self.bytes.len) return error.OutOfBounds;
        @memcpy(buf, self.bytes[start..end]);
    }

    fn peekImpl(ctx: *anyopaque, offset: u64, len: usize) ?[]const u8 {
        const self: *MemorySource = @ptrCast(@alignCast(ctx));
        const start: usize = std.math.cast(usize, offset) orelse return null;
        const end = std.math.add(usize, start, len) catch return null;
        if (end > self.bytes.len) return null;
        return self.bytes[start..end];
    }

    fn sizeImpl(ctx: *anyopaque) ?u64 {
        const self: *MemorySource = @ptrCast(@alignCast(ctx));
        return self.bytes.len;
    }
};

/// A set of fetched byte ranges ("chunks"). Used by streaming hosts that fetch
/// arbitrary ranges (HTTP Range requests, `File.slice`, `pread`, ...) and stage
/// them here. A `read`/`peek` is satisfied when a single resident chunk fully
/// covers the requested range; otherwise the missing range is recorded in
/// `needed_offset`/`needed_len` and `error.OutOfBounds` is returned so the host
/// can fetch exactly what is required and retry.
///
/// Chunks are owned elsewhere (e.g. WASM linear memory staged by JS); the store
/// only references them.
pub const SliceStore = struct {
    pub const Chunk = struct {
        offset: u64,
        bytes: []const u8,
    };

    chunks: std.ArrayListUnmanaged(Chunk) = .empty,
    total_size: ?u64 = null,
    /// Last missing range (valid after a `read`/`peek` miss).
    needed_offset: u64 = 0,
    needed_len: usize = 0,

    pub fn deinit(self: *SliceStore, alloc: Allocator) void {
        self.chunks.deinit(alloc);
    }

    pub fn addChunk(self: *SliceStore, alloc: Allocator, offset: u64, bytes: []const u8) !void {
        try self.chunks.append(alloc, .{ .offset = offset, .bytes = bytes });
    }

    /// Drop all staged ranges (retaining capacity). The backing buffers are
    /// owned elsewhere and must be freed by the caller. Parsed metadata is
    /// unaffected (it lives in the GeoTIFF arena), so a handle can keep
    /// decoding after a `clear` — the next read simply re-stages its tiles.
    pub fn clear(self: *SliceStore) void {
        self.chunks.clearRetainingCapacity();
        self.needed_len = 0;
    }

    pub fn source(self: *SliceStore) Source {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = Source.VTable{
        .read = readImpl,
        .peek = peekImpl,
        .size = sizeImpl,
    };

    /// Find a chunk fully covering `[offset, offset+len)` and return the view.
    fn covering(self: *SliceStore, offset: u64, len: usize) ?[]const u8 {
        for (self.chunks.items) |c| {
            if (offset < c.offset) continue;
            const rel = offset - c.offset;
            const relu: usize = std.math.cast(usize, rel) orelse continue;
            if (relu > c.bytes.len) continue;
            if (c.bytes.len - relu < len) continue;
            return c.bytes[relu .. relu + len];
        }
        return null;
    }

    fn recordMissing(self: *SliceStore, offset: u64, len: usize) void {
        self.needed_offset = offset;
        self.needed_len = len;
    }

    fn readImpl(ctx: *anyopaque, offset: u64, buf: []u8) SourceError!void {
        const self: *SliceStore = @ptrCast(@alignCast(ctx));
        if (self.covering(offset, buf.len)) |view| {
            @memcpy(buf, view);
            return;
        }
        self.recordMissing(offset, buf.len);
        return error.OutOfBounds;
    }

    fn peekImpl(ctx: *anyopaque, offset: u64, len: usize) ?[]const u8 {
        const self: *SliceStore = @ptrCast(@alignCast(ctx));
        if (self.covering(offset, len)) |view| return view;
        self.recordMissing(offset, len);
        return null;
    }

    fn sizeImpl(ctx: *anyopaque) ?u64 {
        const self: *SliceStore = @ptrCast(@alignCast(ctx));
        return self.total_size;
    }
};

test "MemorySource read/peek/size" {
    const data = [_]u8{ 1, 2, 3, 4, 5 };
    var ms = MemorySource.init(&data);
    const s = ms.source();
    try std.testing.expectEqual(@as(?u64, 5), s.size());

    const view = s.peek(1, 3).?;
    try std.testing.expectEqualSlices(u8, &.{ 2, 3, 4 }, view);
    try std.testing.expectEqual(@as(?[]const u8, null), s.peek(3, 3));

    var buf: [2]u8 = undefined;
    try s.read(3, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5 }, &buf);
    try std.testing.expectError(error.OutOfBounds, s.read(4, &buf));
}

test "SliceStore covers, records missing, and retries" {
    const alloc = std.testing.allocator;
    var store = SliceStore{ .total_size = 100 };
    defer store.deinit(alloc);
    const s = store.source();

    var buf: [4]u8 = undefined;
    try std.testing.expectError(error.OutOfBounds, s.read(10, &buf));
    try std.testing.expectEqual(@as(u64, 10), store.needed_offset);
    try std.testing.expectEqual(@as(usize, 4), store.needed_len);

    const chunk = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    try store.addChunk(alloc, 8, &chunk); // covers file bytes [8, 18)
    try s.read(10, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 2, 3, 4, 5 }, &buf);
    // peek is zero-copy from the chunk
    try std.testing.expectEqualSlices(u8, &.{ 2, 3, 4 }, s.peek(10, 3).?);
}
