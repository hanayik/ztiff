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

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len < 2) {
        std.debug.print(
            \\zig-geotiff — a pure-Zig GeoTIFF reader
            \\
            \\Usage: geotiff <file.tif> [image-index]
            \\
        , .{});
        return error.TooFewArguments;
    }

    const path = argv[1];
    const image_index: usize = if (argv.len >= 3)
        try std.fmt.parseInt(usize, argv[2], 10)
    else
        0;

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(bytes);

    var tiff = try geotiff.GeoTIFF.fromBytes(gpa, bytes);
    defer tiff.deinit();

    std.debug.print("file: {s}\n", .{path});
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
