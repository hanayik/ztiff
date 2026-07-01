//! TIFF/GeoTIFF constants: field types, tag dictionary, photometric
//! interpretations and GeoKey names.
//!
//! This mirrors `src/globals.js` from geotiff.js. Everything here is pure data
//! plus small pure lookup functions.

const std = @import("std");

/// TIFF field (value) types, as stored in an IFD entry.
pub const FieldType = enum(u16) {
    byte = 1,
    ascii = 2,
    short = 3,
    long = 4,
    rational = 5,
    sbyte = 6,
    undefined = 7,
    sshort = 8,
    slong = 9,
    srational = 10,
    float = 11,
    double = 12,
    ifd = 13,
    long8 = 16,
    slong8 = 17,
    ifd8 = 18,
    _,

    /// Size in bytes of a single element of this field type.
    pub fn size(self: FieldType) u32 {
        return switch (self) {
            .byte, .ascii, .sbyte, .undefined => 1,
            .short, .sshort => 2,
            .long, .slong, .float, .ifd => 4,
            .rational, .srational, .double, .long8, .slong8, .ifd8 => 8,
            else => 0,
        };
    }
};

/// Photometric interpretation values (TIFF tag 262).
pub const Photometric = enum(u16) {
    white_is_zero = 0,
    black_is_zero = 1,
    rgb = 2,
    palette = 3,
    transparency_mask = 4,
    cmyk = 5,
    ycbcr = 6,
    cielab = 8,
    icclab = 9,
    _,
};

/// ExtraSamples tag values (TIFF tag 338).
pub const ExtraSamples = enum(u16) {
    unspecified = 0,
    assocalpha = 1,
    unassalpha = 2,
    _,
};

/// Sample format values (TIFF tag 339).
pub const SampleFormat = enum(u16) {
    uint = 1,
    int = 2,
    float = 3,
    _,
};

/// A single tag definition entry.
pub const TagDef = struct {
    tag: u16,
    name: []const u8,
    type: ?FieldType = null,
    is_array: bool = false,
    eager: bool = false,
};

/// The well-known TIFF/GeoTIFF tag dictionary, mirroring geotiff.js.
/// Only tags that the decoder consults need precise `type`/`is_array`
/// information; the rest are present for naming/inspection.
pub const tag_dictionary = [_]TagDef{
    .{ .tag = 254, .name = "NewSubfileType", .type = .long, .eager = true },
    .{ .tag = 255, .name = "SubfileType", .type = .short, .eager = true },
    .{ .tag = 256, .name = "ImageWidth", .type = .short, .eager = true },
    .{ .tag = 257, .name = "ImageLength", .type = .short, .eager = true },
    .{ .tag = 258, .name = "BitsPerSample", .type = .short, .is_array = true, .eager = true },
    .{ .tag = 259, .name = "Compression", .type = .short, .eager = true },
    .{ .tag = 262, .name = "PhotometricInterpretation", .type = .short, .eager = true },
    .{ .tag = 263, .name = "Threshholding", .type = .short },
    .{ .tag = 264, .name = "CellWidth", .type = .short },
    .{ .tag = 265, .name = "CellLength", .type = .short },
    .{ .tag = 266, .name = "FillOrder", .type = .short },
    .{ .tag = 269, .name = "DocumentName", .type = .ascii },
    .{ .tag = 270, .name = "ImageDescription", .type = .ascii },
    .{ .tag = 271, .name = "Make", .type = .ascii },
    .{ .tag = 272, .name = "Model", .type = .ascii },
    .{ .tag = 273, .name = "StripOffsets", .type = .short, .is_array = true },
    .{ .tag = 274, .name = "Orientation", .type = .short },
    .{ .tag = 277, .name = "SamplesPerPixel", .type = .short, .eager = true },
    .{ .tag = 278, .name = "RowsPerStrip", .type = .short, .eager = true },
    .{ .tag = 279, .name = "StripByteCounts", .type = .long, .is_array = true },
    .{ .tag = 280, .name = "MinSampleValue", .type = .short, .is_array = true },
    .{ .tag = 281, .name = "MaxSampleValue", .type = .short, .is_array = true },
    .{ .tag = 282, .name = "XResolution", .type = .rational },
    .{ .tag = 283, .name = "YResolution", .type = .rational },
    .{ .tag = 284, .name = "PlanarConfiguration", .type = .short, .eager = true },
    .{ .tag = 285, .name = "PageName", .type = .ascii },
    .{ .tag = 286, .name = "XPosition", .type = .rational },
    .{ .tag = 287, .name = "YPosition", .type = .rational },
    .{ .tag = 288, .name = "FreeOffsets", .type = .long },
    .{ .tag = 289, .name = "FreeByteCounts", .type = .long },
    .{ .tag = 290, .name = "GrayResponseUnit", .type = .short },
    .{ .tag = 291, .name = "GrayResponseCurve", .type = .short, .is_array = true },
    .{ .tag = 292, .name = "T4Options", .type = .long },
    .{ .tag = 293, .name = "T6Options", .type = .long },
    .{ .tag = 296, .name = "ResolutionUnit", .type = .short },
    .{ .tag = 297, .name = "PageNumber", .type = .short, .is_array = true },
    .{ .tag = 301, .name = "TransferFunction", .type = .short, .is_array = true },
    .{ .tag = 305, .name = "Software", .type = .ascii },
    .{ .tag = 306, .name = "DateTime", .type = .ascii },
    .{ .tag = 315, .name = "Artist", .type = .ascii },
    .{ .tag = 316, .name = "HostComputer", .type = .ascii },
    .{ .tag = 317, .name = "Predictor", .type = .short },
    .{ .tag = 318, .name = "WhitePoint", .type = .rational, .is_array = true },
    .{ .tag = 319, .name = "PrimaryChromaticities", .type = .rational, .is_array = true },
    .{ .tag = 320, .name = "ColorMap", .type = .short, .is_array = true },
    .{ .tag = 321, .name = "HalftoneHints", .type = .short, .is_array = true },
    .{ .tag = 322, .name = "TileWidth", .type = .short, .eager = true },
    .{ .tag = 323, .name = "TileLength", .type = .short, .eager = true },
    .{ .tag = 324, .name = "TileOffsets", .type = .long, .is_array = true },
    .{ .tag = 325, .name = "TileByteCounts", .type = .short, .is_array = true },
    .{ .tag = 332, .name = "InkSet", .type = .short },
    .{ .tag = 333, .name = "InkNames", .type = .ascii },
    .{ .tag = 334, .name = "NumberOfInks", .type = .short },
    .{ .tag = 336, .name = "DotRange", .type = .byte, .is_array = true },
    .{ .tag = 337, .name = "TargetPrinter", .type = .ascii },
    .{ .tag = 338, .name = "ExtraSamples", .type = .byte, .is_array = true, .eager = true },
    .{ .tag = 339, .name = "SampleFormat", .type = .short, .is_array = true, .eager = true },
    .{ .tag = 340, .name = "SMinSampleValue", .is_array = true },
    .{ .tag = 341, .name = "SMaxSampleValue", .is_array = true },
    .{ .tag = 342, .name = "TransferRange", .type = .short, .is_array = true },
    .{ .tag = 347, .name = "JPEGTables", .is_array = true, .eager = true },
    .{ .tag = 529, .name = "YCbCrCoefficients", .type = .rational, .is_array = true },
    .{ .tag = 530, .name = "YCbCrSubSampling", .type = .short, .is_array = true },
    .{ .tag = 531, .name = "YCbCrPositioning", .type = .short },
    .{ .tag = 532, .name = "ReferenceBlackWhite", .type = .long, .is_array = true },
    .{ .tag = 330, .name = "SubIFDs", .is_array = true },
    .{ .tag = 700, .name = "XMP" },
    .{ .tag = 33432, .name = "Copyright", .type = .ascii },
    .{ .tag = 33723, .name = "IPTC" },
    .{ .tag = 34377, .name = "Photoshop" },
    .{ .tag = 34412, .name = "CZ_LSMINFO" },
    .{ .tag = 34675, .name = "ICC Profile" },
    .{ .tag = 42112, .name = "GDAL_METADATA" },
    .{ .tag = 42113, .name = "GDAL_NODATA", .type = .ascii, .eager = true },
    .{ .tag = 33550, .name = "ModelPixelScale", .type = .double, .is_array = true, .eager = true },
    .{ .tag = 33922, .name = "ModelTiepoint", .type = .double, .is_array = true, .eager = true },
    .{ .tag = 34264, .name = "ModelTransformation", .type = .double, .is_array = true, .eager = true },
    .{ .tag = 34735, .name = "GeoKeyDirectory", .type = .short, .is_array = true, .eager = true },
    .{ .tag = 34736, .name = "GeoDoubleParams", .type = .double, .is_array = true, .eager = true },
    .{ .tag = 34737, .name = "GeoAsciiParams", .type = .ascii, .eager = true },
    .{ .tag = 50674, .name = "LercParameters", .eager = true },
};

/// Look up a tag definition by its numeric id.
pub fn tagDef(tag: u16) ?TagDef {
    for (tag_dictionary) |def| {
        if (def.tag == tag) return def;
    }
    return null;
}

/// Resolve a tag name to its numeric id (comptime-friendly linear scan).
pub fn tagByName(name: []const u8) ?u16 {
    for (tag_dictionary) |def| {
        if (std.mem.eql(u8, def.name, name)) return def.tag;
    }
    return null;
}

/// GeoKey id -> name mapping (subset used for parsing the GeoKeyDirectory).
pub const GeoKey = struct { id: u16, name: []const u8 };

pub const geo_key_names = [_]GeoKey{
    .{ .id = 1024, .name = "GTModelTypeGeoKey" },
    .{ .id = 1025, .name = "GTRasterTypeGeoKey" },
    .{ .id = 1026, .name = "GTCitationGeoKey" },
    .{ .id = 2048, .name = "GeographicTypeGeoKey" },
    .{ .id = 2049, .name = "GeogCitationGeoKey" },
    .{ .id = 2050, .name = "GeogGeodeticDatumGeoKey" },
    .{ .id = 2051, .name = "GeogPrimeMeridianGeoKey" },
    .{ .id = 2052, .name = "GeogLinearUnitsGeoKey" },
    .{ .id = 2053, .name = "GeogLinearUnitSizeGeoKey" },
    .{ .id = 2054, .name = "GeogAngularUnitsGeoKey" },
    .{ .id = 2055, .name = "GeogAngularUnitSizeGeoKey" },
    .{ .id = 2056, .name = "GeogEllipsoidGeoKey" },
    .{ .id = 2057, .name = "GeogSemiMajorAxisGeoKey" },
    .{ .id = 2058, .name = "GeogSemiMinorAxisGeoKey" },
    .{ .id = 2059, .name = "GeogInvFlatteningGeoKey" },
    .{ .id = 2060, .name = "GeogAzimuthUnitsGeoKey" },
    .{ .id = 2061, .name = "GeogPrimeMeridianLongGeoKey" },
    .{ .id = 2062, .name = "GeogTOWGS84GeoKey" },
    .{ .id = 3072, .name = "ProjectedCSTypeGeoKey" },
    .{ .id = 3073, .name = "PCSCitationGeoKey" },
    .{ .id = 3074, .name = "ProjectionGeoKey" },
    .{ .id = 3075, .name = "ProjCoordTransGeoKey" },
    .{ .id = 3076, .name = "ProjLinearUnitsGeoKey" },
    .{ .id = 3077, .name = "ProjLinearUnitSizeGeoKey" },
    .{ .id = 3078, .name = "ProjStdParallel1GeoKey" },
    .{ .id = 3079, .name = "ProjStdParallel2GeoKey" },
    .{ .id = 3080, .name = "ProjNatOriginLongGeoKey" },
    .{ .id = 3081, .name = "ProjNatOriginLatGeoKey" },
    .{ .id = 3082, .name = "ProjFalseEastingGeoKey" },
    .{ .id = 3083, .name = "ProjFalseNorthingGeoKey" },
    .{ .id = 3084, .name = "ProjFalseOriginLongGeoKey" },
    .{ .id = 3085, .name = "ProjFalseOriginLatGeoKey" },
    .{ .id = 3086, .name = "ProjFalseOriginEastingGeoKey" },
    .{ .id = 3087, .name = "ProjFalseOriginNorthingGeoKey" },
    .{ .id = 3088, .name = "ProjCenterLongGeoKey" },
    .{ .id = 3089, .name = "ProjCenterLatGeoKey" },
    .{ .id = 3090, .name = "ProjCenterEastingGeoKey" },
    .{ .id = 3091, .name = "ProjCenterNorthingGeoKey" },
    .{ .id = 3092, .name = "ProjScaleAtNatOriginGeoKey" },
    .{ .id = 3093, .name = "ProjScaleAtCenterGeoKey" },
    .{ .id = 3094, .name = "ProjAzimuthAngleGeoKey" },
    .{ .id = 3095, .name = "ProjStraightVertPoleLongGeoKey" },
    .{ .id = 3096, .name = "ProjRectifiedGridAngleGeoKey" },
    .{ .id = 4096, .name = "VerticalCSTypeGeoKey" },
    .{ .id = 4097, .name = "VerticalCitationGeoKey" },
    .{ .id = 4098, .name = "VerticalDatumGeoKey" },
    .{ .id = 4099, .name = "VerticalUnitsGeoKey" },
};

pub fn geoKeyName(id: u16) ?[]const u8 {
    for (geo_key_names) |k| {
        if (k.id == id) return k.name;
    }
    return null;
}

test "field type sizes" {
    try std.testing.expectEqual(@as(u32, 1), FieldType.byte.size());
    try std.testing.expectEqual(@as(u32, 2), FieldType.short.size());
    try std.testing.expectEqual(@as(u32, 4), FieldType.long.size());
    try std.testing.expectEqual(@as(u32, 8), FieldType.double.size());
    try std.testing.expectEqual(@as(u32, 8), FieldType.rational.size());
}

test "tag lookup round-trips" {
    try std.testing.expectEqual(@as(?u16, 256), tagByName("ImageWidth"));
    try std.testing.expectEqualStrings("ImageWidth", tagDef(256).?.name);
    try std.testing.expect(tagDef(258).?.is_array);
    try std.testing.expectEqual(@as(?[]const u8, null), geoKeyName(9999));
    try std.testing.expectEqualStrings("GTModelTypeGeoKey", geoKeyName(1024).?);
}
