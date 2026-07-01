//! Native `geotiff` command-line entry point.
//!
//! Reads a (Geo)TIFF from disk and prints metadata plus a deterministic raster
//! summary (per-sample count/min/max/sum) that doubles as a differential-test
//! fingerprint against geotiff.js. Uses Zig 0.16's `std.process.Init` model.
//!
//! Usage:
//!   geotiff <file.tif> [image-index]

const std = @import("std");
const geotiff = @import("geotiff");
const FileSource = geotiff.FileSource;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 2 or (std.mem.eql(u8, argv[1], "--stream") and argv.len < 3)) {
        std.debug.print(
            \\zig-geotiff — a pure-Zig GeoTIFF reader
            \\
            \\Usage: geotiff [--stream] <file.tif> [image-index]
            \\
            \\  --stream   parse metadata and read rasters via positioned file
            \\             reads instead of loading the whole file into memory.
            \\
        , .{});
        return error.TooFewArguments;
    }

    const path = argv[1];
    // `geotiff --stream <file> [index]` opens the file as a synchronous,
    // positioned-read source and streams only the byte ranges it needs —
    // demonstrating that the whole file never has to be resident.
    const stream = std.mem.eql(u8, path, "--stream");
    const file_path = if (stream) argv[2] else path;
    const idx_arg: usize = if (stream) 3 else 2;
    const image_index: usize = if (argv.len > idx_arg)
        try std.fmt.parseInt(usize, argv[idx_arg], 10)
    else
        0;

    var file_source: FileSource = undefined;
    var opened: ?std.Io.File = null;
    defer if (opened) |f| f.close(io);

    var tiff = blk: {
        if (stream) {
            const f = try std.Io.Dir.cwd().openFile(io, file_path, .{});
            opened = f;
            file_source = try FileSource.init(f, io);
            break :blk try geotiff.GeoTIFF.fromSource(gpa, file_source.source());
        } else {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file_path, gpa, .unlimited);
            // Leaked deliberately for the lifetime of `tiff` (freed at exit).
            break :blk try geotiff.GeoTIFF.fromBytes(gpa, bytes);
        }
    };
    defer tiff.deinit();

    std.debug.print("file: {s}{s}\n", .{ file_path, if (stream) " (streaming)" else "" });
    std.debug.print("little_endian: {}  big_tiff: {}  images: {d}\n", .{
        tiff.little_endian, tiff.big_tiff, tiff.imageCount(),
    });

    const image = try tiff.getImage(image_index);
    std.debug.print(
        "image[{d}]: {d}x{d} samples={d} tiled={} planar={d} compression={d} predictor={d}\n",
        .{
            image_index,        image.width(),             image.height(),
            image.samplesPerPixel(), image.isTiled(),       image.planarConfiguration(),
            image.compressionId(),   image.predictorId(),
        },
    );

    if (geotiff.getBoundingBox(image)) |bbox| {
        std.debug.print("bbox: [{d}, {d}, {d}, {d}]\n", .{ bbox[0], bbox[1], bbox[2], bbox[3] });
    } else |_| {}
    if (geotiff.getResolution(image)) |res| {
        std.debug.print("resolution: [{d}, {d}, {d}]\n", .{ res[0], res[1], res[2] });
    } else |_| {}

    const raster = try image.readRasters(gpa, .{});
    defer {
        for (raster.data) |arr| switch (arr) {
            inline else => |v| gpa.free(v),
        };
        gpa.free(raster.data);
    }
    std.debug.print("raster: {d}x{d} samples={d}\n", .{ raster.width, raster.height, raster.samples });
    for (raster.data, 0..) |arr, s| {
        var min: f64 = std.math.inf(f64);
        var max: f64 = -std.math.inf(f64);
        var sum: f64 = 0;
        for (0..arr.len()) |i| {
            const v = arr.get(i);
            min = @min(min, v);
            max = @max(max, v);
            sum += v;
        }
        std.debug.print("  sample[{d}]: n={d} min={d} max={d} sum={d}\n", .{ s, arr.len(), min, max, sum });
    }
}
