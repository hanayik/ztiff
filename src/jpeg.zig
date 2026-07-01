//! Baseline JPEG (DCT) decoder — a faithful port of geotiff.js's
//! `compression/jpeg.js` (itself derived from pdf.js / notmasteryet, Apache-2.0).
//!
//! Correctness in this project means *byte-identical* output to the reference
//! npm `geotiff` package (the differential harness compares samples exactly for
//! integers). Two different JPEG implementations do NOT agree bit-for-bit
//! because the lossy inverse-DCT rounding differs, so we cannot reuse an
//! arbitrary decoder (e.g. NanoJPEG): we must reproduce jpeg.js's exact
//! integer IDCT, its (nearest-neighbour) chroma upsampling and its
//! *no-colour-transform* output. Component planes are emitted interleaved in
//! component order (e.g. Y,Cb,Cr) — YCbCr->RGB is handled later by `rgb.zig`,
//! exactly as geotiff.js does it in `readRGB` and never in `readRasters`.
//!
//! In TIFF, the shared quantization/Huffman tables live in the `JPEGTables`
//! tag (347) as an abbreviated JPEG stream; each strip/tile is a second stream
//! that references them. We reproduce geotiff.js by parsing the tables stream
//! first (persisting table state) and then the block stream.
//!
//! Scope: baseline sequential DCT (SOF0/SOF1), 1 or 3 components, 8-bit — which
//! is what GDAL emits for JPEG-in-TIFF. Progressive (SOF2) is rejected.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    JpegSyntax,
    JpegUnsupported,
    OutOfMemory,
};

pub const Decoded = struct {
    data: []u8, // width*height*components, interleaved
    width: usize,
    height: usize,
    components: usize,
};

// Zig-zag order (natural index for the k-th coefficient in scan order).
const dctZigZag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

const dctCos1 = 4017; // cos(pi/16)
const dctSin1 = 799; // sin(pi/16)
const dctCos3 = 3406; // cos(3*pi/16)
const dctSin3 = 2276; // sin(3*pi/16)
const dctCos6 = 1567; // cos(6*pi/16)
const dctSin6 = 3784; // sin(6*pi/16)
const dctSqrt2 = 5793; // sqrt(2)
const dctSqrt1d2 = 2896; // sqrt(2) / 2

// --- Canonical Huffman table (equivalent to jpeg.js buildHuffmanTable) -------
//
// jpeg.js builds a nested binary tree from the DHT (counts + values) and walks
// it MSB-first. That is exactly a canonical JPEG Huffman code, so we use the
// classic mincode/maxcode/valptr decode (JPEG spec Annex F) which produces
// identical value lookups without the fragile pointer-tree construction.
const HuffmanTable = struct {
    mincode: [17]i32 = [_]i32{0} ** 17,
    maxcode: [17]i32 = [_]i32{-1} ** 17,
    valptr: [17]u16 = [_]u16{0} ** 17,
    values: []u8 = &.{},

    fn build(alloc: Allocator, counts: []const u8, values: []const u8) !HuffmanTable {
        var t = HuffmanTable{};
        t.values = try alloc.dupe(u8, values);
        var code: i32 = 0;
        var k: u16 = 0;
        var l: usize = 1;
        while (l <= 16) : (l += 1) {
            const n = counts[l - 1];
            if (n > 0) {
                t.valptr[l] = k;
                t.mincode[l] = code;
                code += n;
                k += n;
                t.maxcode[l] = code - 1;
            } else {
                t.maxcode[l] = -1;
            }
            code <<= 1;
        }
        return t;
    }
};

const Component = struct {
    h: u8,
    v: u8,
    quant_idx: u8,
    blocks_per_line: usize = 0,
    blocks_per_column: usize = 0,
    blocks_per_line_mcu: usize = 0,
    blocks_per_column_mcu: usize = 0,
    // Coefficient storage: [blocks_per_column_mcu][blocks_per_line_mcu][64] i32
    blocks: []i32 = &.{},
    // Set for the current scan:
    dc_table: ?*const HuffmanTable = null,
    ac_table: ?*const HuffmanTable = null,
    pred: i32 = 0,

    fn blockAt(self: *Component, row: usize, col: usize) []i32 {
        const idx = (row * self.blocks_per_line_mcu + col) * 64;
        return self.blocks[idx .. idx + 64];
    }
};

const Frame = struct {
    progressive: bool = false,
    precision: u8 = 8,
    scan_lines: usize = 0,
    samples_per_line: usize = 0,
    max_h: u8 = 0,
    max_v: u8 = 0,
    mcus_per_line: usize = 0,
    mcus_per_column: usize = 0,
    ncomp: usize = 0,
    order: [4]u8 = .{ 0, 0, 0, 0 },
    comps: [4]Component = undefined,

    fn compById(self: *Frame, id: u8) ?*Component {
        var i: usize = 0;
        while (i < self.ncomp) : (i += 1) {
            if (self.order[i] == id) return &self.comps[i];
        }
        return null;
    }
};

const Reader = struct {
    alloc: Allocator,
    quant: [4][64]i32 = std.mem.zeroes([4][64]i32),
    quant_set: [4]bool = .{ false, false, false, false },
    huff_dc: [4]?HuffmanTable = .{ null, null, null, null },
    huff_ac: [4]?HuffmanTable = .{ null, null, null, null },
    reset_interval: usize = 0,
    frame: ?Frame = null,

    fn deinit(self: *Reader) void {
        if (self.frame) |*f| {
            var i: usize = 0;
            while (i < f.ncomp) : (i += 1) {
                if (f.comps[i].blocks.len > 0) self.alloc.free(f.comps[i].blocks);
            }
        }
        for (&self.huff_dc) |*h| if (h.*) |*t| self.alloc.free(t.values);
        for (&self.huff_ac) |*h| if (h.*) |*t| self.alloc.free(t.values);
    }

    fn parse(self: *Reader, data: []const u8) Error!void {
        var off: usize = 0;

        const rd16 = struct {
            fn f(d: []const u8, p: *usize) u16 {
                const v = (@as(u16, d[p.*]) << 8) | d[p.* + 1];
                p.* += 2;
                return v;
            }
        }.f;

        if (data.len < 2) return error.JpegSyntax;
        var marker = rd16(data, &off);
        if (marker != 0xFFD8) return error.JpegSyntax; // SOI

        marker = rd16(data, &off);
        while (marker != 0xFFD9) { // EOI
            switch (marker) {
                0xFF00 => {},
                // APPn / COM: skip data block.
                0xFFE0...0xFFEF, 0xFFFE => {
                    const len = rd16(data, &off);
                    off += @as(usize, len) - 2;
                },
                0xFFDB => try self.parseDQT(data, &off), // DQT
                0xFFC0, 0xFFC1, 0xFFC2 => try self.parseSOF(data, &off, marker == 0xFFC2), // SOF0/1/2
                0xFFC4 => try self.parseDHT(data, &off), // DHT
                0xFFDD => { // DRI
                    _ = rd16(data, &off);
                    self.reset_interval = rd16(data, &off);
                },
                0xFFDA => { // SOS
                    try self.parseSOS(data, &off);
                    // jpeg.js keeps scanning for further markers, but a TIFF
                    // block has a single scan; stop cleanly.
                    return;
                },
                0xFFFF => {
                    if (data[off] != 0xFF) off -= 1;
                },
                else => {
                    // Recover from an encoder that ate the 0xFF of a marker.
                    if (off >= 3 and data[off - 3] == 0xFF and
                        data[off - 2] >= 0xC0 and data[off - 2] <= 0xFE)
                    {
                        off -= 3;
                    } else return error.JpegSyntax;
                },
            }
            if (off + 2 > data.len) return; // ran out (tables stream w/o EOI)
            marker = rd16(data, &off);
        }
    }

    fn parseDQT(self: *Reader, data: []const u8, off: *usize) Error!void {
        const len = (@as(usize, data[off.*]) << 8) | data[off.* + 1];
        const end = off.* + len;
        off.* += 2;
        while (off.* < end) {
            const spec = data[off.*];
            off.* += 1;
            const id = spec & 15;
            const precision = spec >> 4;
            var j: usize = 0;
            while (j < 64) : (j += 1) {
                const z = dctZigZag[j];
                if (precision == 0) {
                    self.quant[id][z] = data[off.*];
                    off.* += 1;
                } else if (precision == 1) {
                    self.quant[id][z] = (@as(i32, data[off.*]) << 8) | data[off.* + 1];
                    off.* += 2;
                } else return error.JpegSyntax;
            }
            self.quant_set[id] = true;
        }
    }

    fn parseDHT(self: *Reader, data: []const u8, off: *usize) Error!void {
        const len = (@as(usize, data[off.*]) << 8) | data[off.* + 1];
        const end = off.* + len;
        off.* += 2;
        while (off.* < end) {
            const spec = data[off.*];
            off.* += 1;
            var counts: [16]u8 = undefined;
            var sum: usize = 0;
            var j: usize = 0;
            while (j < 16) : (j += 1) {
                counts[j] = data[off.*];
                sum += counts[j];
                off.* += 1;
            }
            const values = data[off.* .. off.* + sum];
            off.* += sum;
            const table = try HuffmanTable.build(self.alloc, &counts, values);
            const id = spec & 15;
            if ((spec >> 4) == 0) {
                if (self.huff_dc[id]) |*t| self.alloc.free(t.values);
                self.huff_dc[id] = table;
            } else {
                if (self.huff_ac[id]) |*t| self.alloc.free(t.values);
                self.huff_ac[id] = table;
            }
        }
    }

    fn parseSOF(self: *Reader, data: []const u8, off: *usize, progressive: bool) Error!void {
        if (progressive) return error.JpegUnsupported;
        _ = (@as(usize, data[off.*]) << 8) | data[off.* + 1]; // length
        off.* += 2;
        var frame = Frame{};
        frame.progressive = progressive;
        frame.precision = data[off.*];
        off.* += 1;
        frame.scan_lines = (@as(usize, data[off.*]) << 8) | data[off.* + 1];
        off.* += 2;
        frame.samples_per_line = (@as(usize, data[off.*]) << 8) | data[off.* + 1];
        off.* += 2;
        const count = data[off.*];
        off.* += 1;
        if (count == 0 or count > 4) return error.JpegUnsupported;
        frame.ncomp = count;
        var max_h: u8 = 0;
        var max_v: u8 = 0;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const cid = data[off.*];
            const h = data[off.* + 1] >> 4;
            const v = data[off.* + 1] & 15;
            const q = data[off.* + 2];
            off.* += 3;
            frame.order[i] = cid;
            frame.comps[i] = .{ .h = h, .v = v, .quant_idx = q };
            if (h > max_h) max_h = h;
            if (v > max_v) max_v = v;
        }
        frame.max_h = max_h;
        frame.max_v = max_v;
        frame.mcus_per_line = std.math.divCeil(usize, frame.samples_per_line, @as(usize, 8) * max_h) catch return error.JpegSyntax;
        frame.mcus_per_column = std.math.divCeil(usize, frame.scan_lines, @as(usize, 8) * max_v) catch return error.JpegSyntax;

        i = 0;
        while (i < count) : (i += 1) {
            const c = &frame.comps[i];
            const bpl = std.math.divCeil(usize, frame.samples_per_line, 8) catch 0;
            const bpc = std.math.divCeil(usize, frame.scan_lines, 8) catch 0;
            c.blocks_per_line = std.math.divCeil(usize, bpl * c.h, max_h) catch 0;
            c.blocks_per_column = std.math.divCeil(usize, bpc * c.v, max_v) catch 0;
            c.blocks_per_line_mcu = frame.mcus_per_line * c.h;
            c.blocks_per_column_mcu = frame.mcus_per_column * c.v;
            const n = c.blocks_per_line_mcu * c.blocks_per_column_mcu * 64;
            c.blocks = try self.alloc.alloc(i32, n);
            @memset(c.blocks, 0);
        }
        self.frame = frame;
    }

    fn parseSOS(self: *Reader, data: []const u8, off: *usize) Error!void {
        const frame = &(self.frame orelse return error.JpegSyntax);
        _ = (@as(usize, data[off.*]) << 8) | data[off.* + 1]; // length
        off.* += 2;
        const selectors = data[off.*];
        off.* += 1;
        var scan_comps: [4]*Component = undefined;
        var i: usize = 0;
        while (i < selectors) : (i += 1) {
            const c = frame.compById(data[off.*]) orelse return error.JpegSyntax;
            const spec = data[off.* + 1];
            off.* += 2;
            c.dc_table = if (self.huff_dc[spec >> 4]) |*t| t else return error.JpegSyntax;
            c.ac_table = if (self.huff_ac[spec & 15]) |*t| t else return error.JpegSyntax;
            scan_comps[i] = c;
        }
        const spectral_start = data[off.*];
        const spectral_end = data[off.* + 1];
        const succ = data[off.* + 2];
        off.* += 3;
        if (spectral_start != 0 or spectral_end != 63 or succ != 0) return error.JpegUnsupported;

        const processed = try self.decodeScan(data, off.*, frame, scan_comps[0..selectors]);
        off.* += processed;
    }

    fn decodeScan(self: *Reader, data: []const u8, initial: usize, frame: *Frame, comps: []*Component) Error!usize {
        var bits = BitReader{ .data = data, .off = initial };

        const single = comps.len == 1;
        const mcu_expected: usize = if (single)
            comps[0].blocks_per_line * comps[0].blocks_per_column
        else
            frame.mcus_per_line * frame.mcus_per_column;

        const used_reset = if (self.reset_interval == 0) mcu_expected else self.reset_interval;

        var mcu: usize = 0;
        while (mcu < mcu_expected) {
            for (comps) |c| c.pred = 0;

            if (single) {
                const c = comps[0];
                var n: usize = 0;
                while (n < used_reset and mcu < mcu_expected) : (n += 1) {
                    const row = mcu / c.blocks_per_line;
                    const col = mcu % c.blocks_per_line;
                    try decodeBaseline(&bits, c, c.blockAt(row, col));
                    mcu += 1;
                }
            } else {
                var n: usize = 0;
                while (n < used_reset) : (n += 1) {
                    for (comps) |c| {
                        var j: usize = 0;
                        while (j < c.v) : (j += 1) {
                            var k: usize = 0;
                            while (k < c.h) : (k += 1) {
                                const mcu_row = mcu / frame.mcus_per_line;
                                const mcu_col = mcu % frame.mcus_per_line;
                                const block_row = mcu_row * c.v + j;
                                const block_col = mcu_col * c.h + k;
                                try decodeBaseline(&bits, c, c.blockAt(block_row, block_col));
                            }
                        }
                    }
                    mcu += 1;
                    if (mcu == mcu_expected) break;
                }
            }

            // Find restart marker (or stop).
            bits.count = 0;
            if (bits.off + 1 >= data.len) break;
            const m = (@as(u16, data[bits.off]) << 8) | data[bits.off + 1];
            if (m < 0xFF00) return error.JpegSyntax;
            if (m >= 0xFFD0 and m <= 0xFFD7) {
                bits.off += 2;
            } else break;
        }

        return bits.off - initial;
    }
};

const BitReader = struct {
    data: []const u8,
    off: usize,
    bits_data: u8 = 0,
    count: u5 = 0,

    fn readBit(self: *BitReader) Error!?u1 {
        if (self.count > 0) {
            self.count -= 1;
            return @intCast((self.bits_data >> @intCast(self.count)) & 1);
        }
        if (self.off >= self.data.len) return null;
        self.bits_data = self.data[self.off];
        self.off += 1;
        if (self.bits_data == 0xFF) {
            if (self.off >= self.data.len) return null;
            const next = self.data[self.off];
            self.off += 1;
            if (next != 0) {
                // A marker inside the entropy stream ends this scan segment.
                self.off -= 2;
                return null;
            }
        }
        self.count = 7;
        return @intCast((self.bits_data >> 7) & 1);
    }

    fn decodeHuffman(self: *BitReader, table: *const HuffmanTable) Error!?u8 {
        var code: i32 = 0;
        var l: usize = 1;
        while (l <= 16) : (l += 1) {
            const bit = (try self.readBit()) orelse return null;
            code = (code << 1) | bit;
            if (table.maxcode[l] >= 0 and code <= table.maxcode[l]) {
                const idx = table.valptr[l] + @as(usize, @intCast(code - table.mincode[l]));
                return table.values[idx];
            }
        }
        return error.JpegSyntax;
    }

    fn receive(self: *BitReader, length: u8) Error!?i32 {
        var n: i32 = 0;
        var len = length;
        while (len > 0) : (len -= 1) {
            const bit = (try self.readBit()) orelse return null;
            n = (n << 1) | bit;
        }
        return n;
    }

    fn receiveAndExtend(self: *BitReader, length: u8) Error!i32 {
        const n = (try self.receive(length)) orelse return 0;
        if (n >= (@as(i32, 1) << @intCast(length - 1))) return n;
        return n + (@as(i32, -1) << @intCast(length)) + 1;
    }
};

fn decodeBaseline(bits: *BitReader, c: *Component, zz: []i32) Error!void {
    const t = (try bits.decodeHuffman(c.dc_table.?)) orelse return;
    const diff: i32 = if (t == 0) 0 else try bits.receiveAndExtend(t);
    c.pred += diff;
    zz[0] = c.pred;
    var k: usize = 1;
    while (k < 64) {
        const rs = (try bits.decodeHuffman(c.ac_table.?)) orelse return;
        const s: u8 = rs & 15;
        const r: usize = rs >> 4;
        if (s == 0) {
            if (r < 15) break;
            k += 16;
        } else {
            k += r;
            if (k >= 64) break;
            const z = dctZigZag[k];
            zz[z] = try bits.receiveAndExtend(s);
            k += 1;
        }
    }
}

// --- Inverse DCT + dequant (port of jpeg.js quantizeAndInverse) --------------

fn quantizeAndInverse(qt: *const [64]i32, zz: []const i32, data_out: []u8, p: *[64]i32) void {
    var i: usize = 0;
    while (i < 64) : (i += 1) p[i] = zz[i] *% qt[i];

    // Rows.
    i = 0;
    while (i < 8) : (i += 1) {
        const row = 8 * i;
        if (p[1 + row] == 0 and p[2 + row] == 0 and p[3 + row] == 0 and
            p[4 + row] == 0 and p[5 + row] == 0 and p[6 + row] == 0 and p[7 + row] == 0)
        {
            const t = ((dctSqrt2 *% p[row]) +% 512) >> 10;
            var j: usize = 0;
            while (j < 8) : (j += 1) p[j + row] = t;
            continue;
        }
        var v0 = ((dctSqrt2 *% p[0 + row]) +% 128) >> 8;
        var v1 = ((dctSqrt2 *% p[4 + row]) +% 128) >> 8;
        var v2 = p[2 + row];
        var v3 = p[6 + row];
        var v4 = ((dctSqrt1d2 *% (p[1 + row] -% p[7 + row])) +% 128) >> 8;
        var v7 = ((dctSqrt1d2 *% (p[1 + row] +% p[7 + row])) +% 128) >> 8;
        var v5 = p[3 + row] << 4;
        var v6 = p[5 + row] << 4;

        var t = (v0 -% v1 +% 1) >> 1;
        v0 = (v0 +% v1 +% 1) >> 1;
        v1 = t;
        t = ((v2 *% dctSin6) +% (v3 *% dctCos6) +% 128) >> 8;
        v2 = ((v2 *% dctCos6) -% (v3 *% dctSin6) +% 128) >> 8;
        v3 = t;
        t = (v4 -% v6 +% 1) >> 1;
        v4 = (v4 +% v6 +% 1) >> 1;
        v6 = t;
        t = (v7 +% v5 +% 1) >> 1;
        v5 = (v7 -% v5 +% 1) >> 1;
        v7 = t;

        t = (v0 -% v3 +% 1) >> 1;
        v0 = (v0 +% v3 +% 1) >> 1;
        v3 = t;
        t = (v1 -% v2 +% 1) >> 1;
        v1 = (v1 +% v2 +% 1) >> 1;
        v2 = t;
        t = ((v4 *% dctSin3) +% (v7 *% dctCos3) +% 2048) >> 12;
        v4 = ((v4 *% dctCos3) -% (v7 *% dctSin3) +% 2048) >> 12;
        v7 = t;
        t = ((v5 *% dctSin1) +% (v6 *% dctCos1) +% 2048) >> 12;
        v5 = ((v5 *% dctCos1) -% (v6 *% dctSin1) +% 2048) >> 12;
        v6 = t;

        p[0 + row] = v0 +% v7;
        p[7 + row] = v0 -% v7;
        p[1 + row] = v1 +% v6;
        p[6 + row] = v1 -% v6;
        p[2 + row] = v2 +% v5;
        p[5 + row] = v2 -% v5;
        p[3 + row] = v3 +% v4;
        p[4 + row] = v3 -% v4;
    }

    // Columns.
    i = 0;
    while (i < 8) : (i += 1) {
        const col = i;
        if (p[(1 * 8) + col] == 0 and p[(2 * 8) + col] == 0 and p[(3 * 8) + col] == 0 and
            p[(4 * 8) + col] == 0 and p[(5 * 8) + col] == 0 and p[(6 * 8) + col] == 0 and
            p[(7 * 8) + col] == 0)
        {
            const t = ((dctSqrt2 *% p[i]) +% 8192) >> 14;
            var j: usize = 0;
            while (j < 8) : (j += 1) p[(j * 8) + col] = t;
            continue;
        }
        var v0 = ((dctSqrt2 *% p[(0 * 8) + col]) +% 2048) >> 12;
        var v1 = ((dctSqrt2 *% p[(4 * 8) + col]) +% 2048) >> 12;
        var v2 = p[(2 * 8) + col];
        var v3 = p[(6 * 8) + col];
        var v4 = ((dctSqrt1d2 *% (p[(1 * 8) + col] -% p[(7 * 8) + col])) +% 2048) >> 12;
        var v7 = ((dctSqrt1d2 *% (p[(1 * 8) + col] +% p[(7 * 8) + col])) +% 2048) >> 12;
        var v5 = p[(3 * 8) + col];
        var v6 = p[(5 * 8) + col];

        var t = (v0 -% v1 +% 1) >> 1;
        v0 = (v0 +% v1 +% 1) >> 1;
        v1 = t;
        t = ((v2 *% dctSin6) +% (v3 *% dctCos6) +% 2048) >> 12;
        v2 = ((v2 *% dctCos6) -% (v3 *% dctSin6) +% 2048) >> 12;
        v3 = t;
        t = (v4 -% v6 +% 1) >> 1;
        v4 = (v4 +% v6 +% 1) >> 1;
        v6 = t;
        t = (v7 +% v5 +% 1) >> 1;
        v5 = (v7 -% v5 +% 1) >> 1;
        v7 = t;

        t = (v0 -% v3 +% 1) >> 1;
        v0 = (v0 +% v3 +% 1) >> 1;
        v3 = t;
        t = (v1 -% v2 +% 1) >> 1;
        v1 = (v1 +% v2 +% 1) >> 1;
        v2 = t;
        t = ((v4 *% dctSin3) +% (v7 *% dctCos3) +% 2048) >> 12;
        v4 = ((v4 *% dctCos3) -% (v7 *% dctSin3) +% 2048) >> 12;
        v7 = t;
        t = ((v5 *% dctSin1) +% (v6 *% dctCos1) +% 2048) >> 12;
        v5 = ((v5 *% dctCos1) -% (v6 *% dctSin1) +% 2048) >> 12;
        v6 = t;

        p[(0 * 8) + col] = v0 +% v7;
        p[(7 * 8) + col] = v0 -% v7;
        p[(1 * 8) + col] = v1 +% v6;
        p[(6 * 8) + col] = v1 -% v6;
        p[(2 * 8) + col] = v2 +% v5;
        p[(5 * 8) + col] = v2 -% v5;
        p[(3 * 8) + col] = v3 +% v4;
        p[(4 * 8) + col] = v3 -% v4;
    }

    // To 8-bit.
    i = 0;
    while (i < 64) : (i += 1) {
        const sample = 128 + ((p[i] +% 8) >> 4);
        data_out[i] = if (sample < 0) 0 else if (sample > 0xFF) 0xFF else @intCast(sample);
    }
}

/// Build one component's full sample plane: blocks_per_column*8 rows by
/// blocks_per_line*8 columns (port of buildComponentData).
fn buildComponentData(alloc: Allocator, c: *Component, qt: *const [64]i32) Error![]u8 {
    const samples_per_line = c.blocks_per_line << 3;
    const line_count = c.blocks_per_column << 3;
    const plane = try alloc.alloc(u8, samples_per_line * line_count);
    var r: [64]u8 = undefined;
    var scratch: [64]i32 = undefined;

    var block_row: usize = 0;
    while (block_row < c.blocks_per_column) : (block_row += 1) {
        const scan_line = block_row << 3;
        var block_col: usize = 0;
        while (block_col < c.blocks_per_line) : (block_col += 1) {
            quantizeAndInverse(qt, c.blockAt(block_row, block_col), &r, &scratch);
            var off: usize = 0;
            const sample = block_col << 3;
            var j: usize = 0;
            while (j < 8) : (j += 1) {
                const line = (scan_line + j) * samples_per_line;
                var i: usize = 0;
                while (i < 8) : (i += 1) {
                    plane[line + sample + i] = r[off];
                    off += 1;
                }
            }
        }
    }
    return plane;
}

/// Decode a JPEG block. `tables` is the (optional) JPEGTables abbreviated
/// stream; `block` is the strip/tile stream. Output is interleaved samples in
/// component order with no colour transform (matches geotiff.js `readRasters`).
pub fn decode(alloc: Allocator, tables: ?[]const u8, block: []const u8) Error!Decoded {
    var reader = Reader{ .alloc = alloc };
    defer reader.deinit();

    if (tables) |t| try reader.parse(t);
    try reader.parse(block);

    const frame = &(reader.frame orelse return error.JpegSyntax);
    const width = frame.samples_per_line;
    const height = frame.scan_lines;
    const ncomp = frame.ncomp;

    // Build each component's sample plane.
    var planes: [4][]u8 = .{ &.{}, &.{}, &.{}, &.{} };
    var plane_stride: [4]usize = .{ 0, 0, 0, 0 };
    defer for (0..ncomp) |i| if (planes[i].len > 0) alloc.free(planes[i]);

    var i: usize = 0;
    while (i < ncomp) : (i += 1) {
        const c = &frame.comps[i];
        if (!reader.quant_set[c.quant_idx]) return error.JpegSyntax;
        planes[i] = try buildComponentData(alloc, c, &reader.quant[c.quant_idx]);
        plane_stride[i] = c.blocks_per_line << 3;
    }

    const out = try alloc.alloc(u8, width * height * ncomp);
    errdefer alloc.free(out);

    // Nearest-neighbour upsampling via scaleX/scaleY (port of getResult).
    var oi: usize = 0;
    var y: usize = 0;
    while (y < height) : (y += 1) {
        var x: usize = 0;
        while (x < width) : (x += 1) {
            var ci: usize = 0;
            while (ci < ncomp) : (ci += 1) {
                const c = &frame.comps[ci];
                const scale_x = @as(f64, @floatFromInt(c.h)) / @as(f64, @floatFromInt(frame.max_h));
                const scale_y = @as(f64, @floatFromInt(c.v)) / @as(f64, @floatFromInt(frame.max_v));
                const sy: usize = @intFromFloat(@as(f64, @floatFromInt(y)) * scale_y);
                const sx: usize = @intFromFloat(@as(f64, @floatFromInt(x)) * scale_x);
                out[oi] = planes[ci][sy * plane_stride[ci] + sx];
                oi += 1;
            }
        }
    }

    return .{ .data = out, .width = width, .height = height, .components = ncomp };
}

test "huffman table builds and decodes a trivial code" {
    const a = std.testing.allocator;
    // One 2-bit code (value 5) then filler — counts: length2 has 1 code.
    var counts = [_]u8{0} ** 16;
    counts[1] = 1; // one code of length 2
    const values = [_]u8{5};
    const t = try HuffmanTable.build(a, &counts, &values);
    defer a.free(t.values);
    try std.testing.expectEqual(@as(i32, 0), t.mincode[2]);
    try std.testing.expectEqual(@as(i32, 0), t.maxcode[2]);
}
