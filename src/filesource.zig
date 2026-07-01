//! Native, synchronous file-backed `Source` (positioned reads / `pread`).
//!
//! This is the native analogue of geotiff.js's `FileSource` (`fs.read` at an
//! offset). Because reads are positioned and synchronous, a native whole-slide
//! viewer can open a multi-gigabyte file and stream only the tiles it paints —
//! metadata parsing and each `readRasters` fetch only touch the byte ranges
//! they need, never the whole file.
//!
//! It is intentionally kept out of `root.zig` (and therefore the WASM build):
//! `wasm32-freestanding` has no filesystem, and the streaming host there uses
//! the `SliceStore` retry protocol (see `wasm.zig`) instead.

const std = @import("std");
const source_mod = @import("source.zig");
const Source = source_mod.Source;
const SourceError = source_mod.SourceError;

pub const FileSource = struct {
    file: std.Io.File,
    io: std.Io,
    file_size: u64,

    /// Wrap an already-open file. Queries its size up front (used to clamp
    /// end-of-file reads and to answer `Source.size`).
    pub fn init(file: std.Io.File, io: std.Io) !FileSource {
        const st = try file.stat(io);
        return .{ .file = file, .io = io, .file_size = st.size };
    }

    pub fn source(self: *FileSource) Source {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = Source.VTable{
        .read = readImpl,
        .peek = peekImpl,
        .size = sizeImpl,
    };

    fn readImpl(ctx: *anyopaque, offset: u64, buf: []u8) SourceError!void {
        const self: *FileSource = @ptrCast(@alignCast(ctx));
        const n = self.file.readPositionalAll(self.io, buf, offset) catch return error.ReadFailed;
        if (n != buf.len) return error.OutOfBounds; // short read (past EOF)
    }

    // File bytes are never resident in memory: always copy via `read`.
    fn peekImpl(ctx: *anyopaque, offset: u64, len: usize) ?[]const u8 {
        _ = ctx;
        _ = offset;
        _ = len;
        return null;
    }

    fn sizeImpl(ctx: *anyopaque) ?u64 {
        const self: *FileSource = @ptrCast(@alignCast(ctx));
        return self.file_size;
    }
};
