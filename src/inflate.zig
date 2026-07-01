//! Fast DEFLATE/zlib inflate, specialized for zig-geotiff's usage: the entire
//! compressed block is resident in memory and the decompressed size is known
//! up front. That lets us beat a general streaming decoder (and pako/zlib) by:
//!
//!   * decoding straight into a preallocated output slice — the output *is* the
//!     history window, so back-references copy directly from it with no
//!     sliding-window wrap logic (the bulk of zlib's `inffast`);
//!   * using a 64-bit bit accumulator refilled in bulk, so the inner loop never
//!     checks input availability (we virtually zero-pad past EOF, exactly like
//!     zlib's "enough input" fast path, so `bits` never underflows);
//!   * two-level Huffman lookup tables built with a faithful port of zlib's
//!     `inflate_table` (`inftrees.c`) and decoded with a port of `inffast.c`.
//!
//! This is a byte-exact DEFLATE decoder (RFC 1951) with a zlib (RFC 1950)
//! wrapper. It is used by `compression.inflateZlib`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    InvalidZlibHeader,
    InvalidBlockType,
    InvalidStoredLength,
    InvalidHuffmanTree,
    InvalidLitLenCode,
    InvalidDistanceCode,
    OutputOverflow,
    OutOfMemory,
};

const MAXBITS = 15;
const ENOUGH_LENS = 852;
const ENOUGH_DISTS = 592;
const ENOUGH_CODES = 512;

// Table entry, laid out like zlib/pako: bits<<24 | op<<16 | val.
//   literal:       op == 0,      val = byte
//   length base:   op & 16,      op & 15 = extra bits, val = base length
//   distance base: op & 16,      op & 15 = extra bits, val = base distance
//   2nd-level ptr:  op & 64 == 0 (and op != 0/16), op = sub-index bits,
//                   val = offset to sub-table; bits = root bits
//   end-of-block:  op & 32
//   invalid:       op & 64
const Code = u32;

inline fn mkCode(bits: u32, op: u32, val: u32) Code {
    return (bits << 24) | (op << 16) | (val & 0xffff);
}

const TableKind = enum { codes, lens, dists };

// Length codes 257..285 base / extra (zlib lbase/lext).
const lbase = [_]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258, 0, 0 };
const lext = [_]u8{ 16, 16, 16, 16, 16, 16, 16, 16, 17, 17, 17, 17, 18, 18, 18, 18, 19, 19, 19, 19, 20, 20, 20, 20, 21, 21, 21, 21, 16, 199, 75 };
const dbase = [_]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577, 0, 0 };
const dext = [_]u8{ 16, 16, 16, 16, 17, 17, 18, 18, 19, 19, 20, 20, 21, 21, 22, 22, 23, 23, 24, 24, 25, 25, 26, 26, 27, 27, 28, 28, 29, 29, 64, 64 };

const code_order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

/// Port of zlib's `inflate_table`. Fills `table` (which must be big enough:
/// ENOUGH_LENS / ENOUGH_DISTS / ENOUGH_CODES) from the per-symbol code `lens`.
/// Returns the resolved root bit count.
fn buildTable(kind: TableKind, lens: []const u16, codes: usize, table: []Code, root_in: u32) Error!u32 {
    var count = [_]u16{0} ** (MAXBITS + 1);
    var offs = [_]u16{0} ** (MAXBITS + 1);

    for (0..codes) |sym| count[lens[sym]] += 1;

    var root: u32 = root_in;
    var max: u32 = MAXBITS;
    while (max >= 1) : (max -= 1) {
        if (count[max] != 0) break;
    }
    if (max == 0) {
        table[0] = mkCode(1, 64, 0);
        table[1] = mkCode(1, 64, 0);
        return 1;
    }
    if (root > max) root = max;

    var min: u32 = 1;
    while (min < max) : (min += 1) {
        if (count[min] != 0) break;
    }
    if (root < min) root = min;

    // over-subscribed / incomplete check
    var left: i32 = 1;
    var len: u32 = 1;
    while (len <= MAXBITS) : (len += 1) {
        left <<= 1;
        left -= @intCast(count[len]);
        if (left < 0) return error.InvalidHuffmanTree;
    }
    if (left > 0 and (kind == .codes or max != 1)) return error.InvalidHuffmanTree;

    offs[1] = 0;
    len = 1;
    while (len < MAXBITS) : (len += 1) offs[len + 1] = offs[len] + count[len];

    // sort symbols by length into `work` (reuse a stack buffer)
    var work: [288]u16 = undefined;
    for (0..codes) |sym| {
        if (lens[sym] != 0) {
            work[offs[lens[sym]]] = @intCast(sym);
            offs[lens[sym]] += 1;
        }
    }

    // base/extra selection
    var use_base: []const u16 = &.{};
    var use_ext: []const u8 = &.{};
    var match: u32 = undefined;
    switch (kind) {
        .codes => match = 20,
        .lens => {
            use_base = &lbase;
            use_ext = &lext;
            match = 257;
        },
        .dists => {
            use_base = &dbase;
            use_ext = &dext;
            match = 0;
        },
    }

    var huff: u32 = 0;
    var sym: usize = 0;
    len = min;
    var next: usize = 0; // index into table for current sub-table
    var curr: u32 = root;
    var drop: u32 = 0;
    var low: u32 = 0xFFFF_FFFF;
    var used: u32 = @as(u32, 1) << @intCast(root);
    const mask: u32 = used - 1;

    if ((kind == .lens and used > ENOUGH_LENS) or (kind == .dists and used > ENOUGH_DISTS))
        return error.InvalidHuffmanTree;

    var fill_off: u32 = 0; // "min" in zlib: offset (1<<curr) to next sub-table

    while (true) {
        const here_bits = len - drop;
        var here: Code = undefined;
        const w = work[sym];
        if (@as(u32, w) + 1 < match) {
            here = mkCode(here_bits, 0, w);
        } else if (@as(u32, w) >= match) {
            here = mkCode(here_bits, use_ext[w - match], use_base[w - match]);
        } else {
            here = mkCode(here_bits, 32 + 64, 0);
        }

        // replicate
        const incr_fill: u32 = @as(u32, 1) << @intCast(len - drop);
        var fill: u32 = @as(u32, 1) << @intCast(curr);
        fill_off = fill;
        while (true) {
            fill -= incr_fill;
            table[next + ((huff >> @intCast(drop)) + fill)] = here;
            if (fill == 0) break;
        }

        // backwards-increment the len-bit code huff
        var incr: u32 = @as(u32, 1) << @intCast(len - 1);
        while (huff & incr != 0) incr >>= 1;
        if (incr != 0) {
            huff &= incr - 1;
            huff += incr;
        } else huff = 0;

        sym += 1;
        count[len] -= 1;
        if (count[len] == 0) {
            if (len == max) break;
            len = lens[work[sym]];
        }

        if (len > root and (huff & mask) != low) {
            if (drop == 0) drop = root;
            next += fill_off; // advance past last sub-table
            curr = len - drop;
            var left2: i32 = @as(i32, 1) << @intCast(curr);
            while (curr + drop < max) {
                left2 -= @intCast(count[curr + drop]);
                if (left2 <= 0) break;
                curr += 1;
                left2 <<= 1;
            }
            used += @as(u32, 1) << @intCast(curr);
            if ((kind == .lens and used > ENOUGH_LENS) or (kind == .dists and used > ENOUGH_DISTS))
                return error.InvalidHuffmanTree;
            low = huff & mask;
            table[low] = mkCode(root, curr, @intCast(next));
        }
    }

    if (huff != 0) {
        table[next + huff] = mkCode(len - drop, 64, 0);
    }

    return root;
}

const BitReader = struct {
    src: []const u8,
    pos: usize = 0,
    hold: u64 = 0,
    bits: u32 = 0,

    /// Refill so at least 57 bits are buffered (enough for one full
    /// length+distance decode: 15+5+15+13 = 48 bits). Past EOF we inject zero
    /// bytes so `bits` never underflows; a valid stream reaches end-of-block
    /// before those zeros are consumed.
    inline fn fill(self: *BitReader) void {
        while (self.bits <= 56) {
            const b: u64 = if (self.pos < self.src.len) self.src[self.pos] else 0;
            self.hold |= b << @intCast(self.bits);
            self.pos += 1;
            self.bits += 8;
        }
    }

    inline fn need(self: *BitReader, n: u32) void {
        if (self.bits < n) self.fill();
    }

    inline fn getBits(self: *BitReader, n: u32) u32 {
        self.need(n);
        const v: u32 = @intCast(self.hold & ((@as(u64, 1) << @intCast(n)) - 1));
        self.hold >>= @intCast(n);
        self.bits -= n;
        return v;
    }

    inline fn dropBits(self: *BitReader, n: u32) void {
        self.hold >>= @intCast(n);
        self.bits -= n;
    }

    inline fn alignByte(self: *BitReader) void {
        const r = self.bits & 7;
        self.dropBits(r);
    }

    /// Real byte position accounting for buffered whole bytes.
    inline fn bytePos(self: *BitReader) usize {
        return self.pos - (self.bits >> 3);
    }
};

fn decodeSym(br: *BitReader, table: []const Code, mask: u32) Error!u16 {
    br.fill();
    var here = table[@as(usize, @intCast(br.hold & mask))];
    while (true) {
        const b: u32 = (here >> 24) & 0xff;
        br.dropBits(b);
        const op: u32 = (here >> 16) & 0xff;
        if (op == 0) return @intCast(here & 0xffff);
        if (op & 64 != 0) return error.InvalidHuffmanTree;
        const idx = (here & 0xffff) + (br.hold & ((@as(u64, 1) << @intCast(op)) - 1));
        here = table[@intCast(idx)];
    }
}

/// Inflate a raw DEFLATE stream (no zlib wrapper) into `out`, returning the
/// number of bytes written. `out` must be at least the true decompressed size.
fn inflateRaw(br: *BitReader, out: []u8) Error!usize {
    var lcode: [ENOUGH_LENS]Code = undefined;
    var dcode: [ENOUGH_DISTS]Code = undefined;
    var ccode: [ENOUGH_CODES]Code = undefined;
    var lens: [320]u16 = undefined;

    var o: usize = 0;

    while (true) {
        const final = br.getBits(1);
        const btype = br.getBits(2);

        switch (btype) {
            0 => {
                // stored
                br.alignByte();
                const bp = br.bytePos();
                if (bp + 4 > br.src.len) return error.InvalidStoredLength;
                const len: usize = @as(usize, br.src[bp]) | (@as(usize, br.src[bp + 1]) << 8);
                const nlen: usize = @as(usize, br.src[bp + 2]) | (@as(usize, br.src[bp + 3]) << 8);
                if ((len ^ 0xFFFF) != nlen) return error.InvalidStoredLength;
                const start = bp + 4;
                if (start + len > br.src.len) return error.InvalidStoredLength;
                if (o + len > out.len) return error.OutputOverflow;
                @memcpy(out[o .. o + len], br.src[start .. start + len]);
                o += len;
                // reset accumulator to just past the stored data
                br.pos = start + len;
                br.hold = 0;
                br.bits = 0;
            },
            1 => {
                // fixed Huffman
                var i: usize = 0;
                while (i < 144) : (i += 1) lens[i] = 8;
                while (i < 256) : (i += 1) lens[i] = 9;
                while (i < 280) : (i += 1) lens[i] = 7;
                while (i < 288) : (i += 1) lens[i] = 8;
                const lbits = try buildTable(.lens, lens[0..288], 288, &lcode, 9);
                i = 0;
                while (i < 32) : (i += 1) lens[i] = 5;
                const dbits = try buildTable(.dists, lens[0..32], 32, &dcode, 5);
                o = try inflateBlock(br, out, o, &lcode, &dcode, lbits, dbits);
            },
            2 => {
                // dynamic Huffman
                const hlit = br.getBits(5) + 257;
                const hdist = br.getBits(5) + 1;
                const hclen = br.getBits(4) + 4;

                var clens = [_]u16{0} ** 19;
                var k: usize = 0;
                while (k < hclen) : (k += 1) clens[code_order[k]] = @intCast(br.getBits(3));
                const cbits = try buildTable(.codes, clens[0..19], 19, &ccode, 7);
                const cmask = (@as(u32, 1) << @intCast(cbits)) - 1;

                const total = hlit + hdist;
                var n: usize = 0;
                while (n < total) {
                    const sym = try decodeSym(br, &ccode, cmask);
                    if (sym < 16) {
                        lens[n] = sym;
                        n += 1;
                    } else if (sym == 16) {
                        if (n == 0) return error.InvalidHuffmanTree;
                        const prev = lens[n - 1];
                        var rep = 3 + br.getBits(2);
                        while (rep > 0) : (rep -= 1) {
                            if (n >= total) return error.InvalidHuffmanTree;
                            lens[n] = prev;
                            n += 1;
                        }
                    } else if (sym == 17) {
                        var rep = 3 + br.getBits(3);
                        while (rep > 0) : (rep -= 1) {
                            if (n >= total) return error.InvalidHuffmanTree;
                            lens[n] = 0;
                            n += 1;
                        }
                    } else { // 18
                        var rep = 11 + br.getBits(7);
                        while (rep > 0) : (rep -= 1) {
                            if (n >= total) return error.InvalidHuffmanTree;
                            lens[n] = 0;
                            n += 1;
                        }
                    }
                }

                const lbits = try buildTable(.lens, lens[0..hlit], hlit, &lcode, 9);
                const dbits = try buildTable(.dists, lens[hlit..total], hdist, &dcode, 6);
                o = try inflateBlock(br, out, o, &lcode, &dcode, lbits, dbits);
            },
            else => return error.InvalidBlockType,
        }

        if (final == 1) break;
    }

    return o;
}

/// Decode one Huffman-coded block's symbols (port of zlib `inffast`, minus the
/// sliding window: history is the output buffer itself). Returns new `o`.
fn inflateBlock(br: *BitReader, out: []u8, o_in: usize, lcode: []const Code, dcode: []const Code, lbits: u32, dbits: u32) Error!usize {
    var o = o_in;
    const lmask: u64 = (@as(u64, 1) << @intCast(lbits)) - 1;
    const dmask: u64 = (@as(u64, 1) << @intCast(dbits)) - 1;

    while (true) {
        br.fill();
        var here = lcode[@as(usize, @intCast(br.hold & lmask))];
        dolen: while (true) {
            const hb: u32 = (here >> 24) & 0xff;
            br.dropBits(hb);
            const op: u32 = (here >> 16) & 0xff;
            if (op == 0) {
                // literal
                if (o >= out.len) return error.OutputOverflow;
                out[o] = @intCast(here & 0xffff);
                o += 1;
                break :dolen;
            } else if (op & 16 != 0) {
                // length base
                var len: usize = here & 0xffff;
                const e = op & 15;
                if (e != 0) {
                    len += @intCast(br.hold & ((@as(u64, 1) << @intCast(e)) - 1));
                    br.dropBits(e);
                }
                var dh = dcode[@as(usize, @intCast(br.hold & dmask))];
                dodist: while (true) {
                    const db: u32 = (dh >> 24) & 0xff;
                    br.dropBits(db);
                    const dop: u32 = (dh >> 16) & 0xff;
                    if (dop & 16 != 0) {
                        var dist: usize = dh & 0xffff;
                        const de = dop & 15;
                        if (de != 0) {
                            dist += @intCast(br.hold & ((@as(u64, 1) << @intCast(de)) - 1));
                            br.dropBits(de);
                        }
                        if (dist > o) return error.InvalidDistanceCode;
                        if (o + len > out.len) return error.OutputOverflow;
                        copyMatch(out, o, dist, len);
                        o += len;
                        break :dolen;
                    } else if (dop & 64 == 0) {
                        const idx = (dh & 0xffff) + (br.hold & ((@as(u64, 1) << @intCast(dop)) - 1));
                        dh = dcode[@intCast(idx)];
                        continue :dodist;
                    } else return error.InvalidDistanceCode;
                }
            } else if (op & 64 == 0) {
                // 2nd-level length code
                const idx = (here & 0xffff) + (br.hold & ((@as(u64, 1) << @intCast(op)) - 1));
                here = lcode[@intCast(idx)];
                continue :dolen;
            } else if (op & 32 != 0) {
                // end of block
                return o;
            } else return error.InvalidLitLenCode;
        }
    }
}

inline fn copyMatch(out: []u8, o: usize, dist: usize, len: usize) void {
    const from = o - dist;
    if (dist >= len) {
        @memcpy(out[o .. o + len], out[from .. from + len]);
    } else if (dist == 1) {
        // run of a single repeated byte
        @memset(out[o .. o + len], out[from]);
    } else {
        // overlapping (run) copy of period `dist`: seed the first period, then
        // grow by doubling so most work is wide @memcpy, not byte-at-a-time.
        @memcpy(out[o .. o + dist], out[from .. from + dist]);
        var have = dist;
        while (have < len) {
            const n = @min(have, len - have);
            @memcpy(out[o + have .. o + have + n], out[o .. o + n]);
            have += n;
        }
    }
}

/// Inflate a zlib-wrapped stream into a freshly allocated buffer of size
/// exactly `expected` (the known decompressed size). Returns owned bytes.
pub fn inflateZlibKnown(alloc: Allocator, input: []const u8, expected: usize) Error![]u8 {
    if (input.len < 2) return error.InvalidZlibHeader;
    const cmf = input[0];
    const flg = input[1];
    if ((cmf & 0x0f) != 8) return error.InvalidZlibHeader; // CM must be deflate
    if (((@as(u16, cmf) << 8) | flg) % 31 != 0) return error.InvalidZlibHeader;
    if (flg & 0x20 != 0) return error.InvalidZlibHeader; // preset dictionary unsupported

    const out = try alloc.alloc(u8, expected);
    errdefer alloc.free(out);

    var br = BitReader{ .src = input[2..] };
    const n = try inflateRaw(&br, out);
    if (n == expected) return out;
    // Shrink to actual size (rare: header hint was inexact).
    const shrunk = try alloc.realloc(out, n);
    return shrunk;
}

// ---------------------------------------------------------------------------

test "inflate round-trips against std deflate compressor" {
    const flate = std.compress.flate;
    const a = std.testing.allocator;

    const originals = [_][]const u8{
        "GeoTIFF deflate test payload " ** 64,
        "abcabcabcabcabcabcabc" ** 100,
        &[_]u8{0} ** 4096,
    };
    for (originals) |original| {
        var buf = std.Io.Writer.Allocating.init(a);
        defer buf.deinit();
        try buf.ensureUnusedCapacity(64);
        const window = try a.alloc(u8, flate.max_window_len);
        defer a.free(window);
        var comp = try flate.Compress.init(&buf.writer, window, .zlib, .default);
        try comp.writer.writeAll(original);
        try comp.finish();
        const compressed = buf.written();

        const restored = try inflateZlibKnown(a, compressed, original.len);
        defer a.free(restored);
        try std.testing.expectEqualSlices(u8, original, restored);
    }
}

test "inflate handles random-ish data (stored + huffman blocks)" {
    const flate = std.compress.flate;
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rnd = prng.random();

    var original = try a.alloc(u8, 50_000);
    defer a.free(original);
    // mix of runs and random bytes to exercise matches and literals
    var i: usize = 0;
    while (i < original.len) {
        if (rnd.boolean()) {
            const run = rnd.intRangeAtMost(usize, 1, 64);
            const b = rnd.int(u8);
            var j: usize = 0;
            while (j < run and i < original.len) : (j += 1) {
                original[i] = b;
                i += 1;
            }
        } else {
            original[i] = rnd.int(u8);
            i += 1;
        }
    }

    var buf = std.Io.Writer.Allocating.init(a);
    defer buf.deinit();
    try buf.ensureUnusedCapacity(64);
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var comp = try flate.Compress.init(&buf.writer, window, .zlib, .default);
    try comp.writer.writeAll(original);
    try comp.finish();

    const restored = try inflateZlibKnown(a, buf.written(), original.len);
    defer a.free(restored);
    try std.testing.expectEqualSlices(u8, original, restored);
}
