//! libjxlz's achieved-depth report through jpegz's JPEG XL validation
//! (libjxlz c5b33238). Each tier is reached with the repository's fixtures:
//! a clean file decodes (DECODED); a sample budget below the frame's stops
//! validation before the frame decodes, and the walk over the frame's
//! header, TOC and extent passes (BOUNDS); a codestream cut short inside its
//! only frame parses its headers but is neither decoded nor bounded
//! (HEADERS); bytes with no signature stop first (NONE). The unchecked parts
//! name boxes the file carries uninterpreted, each only when present.
//! (Damage the walk proves after a reach stop needs a multi-frame file; it
//! is libjxlz's to test.)

const std = @import("std");
const jpegz = @import("jpegz");

/// A bare codestream: no boxes.
const clean = @embedFile("fixtures/jxl_lossless_9x7_rgb8.jxl");
/// A container whose boxes include a jxll level box.
const level_box = @embedFile("fixtures/jxl_lossless_9x7_rgb16.jxl");
/// A container carrying Exif and XMP boxes.
const boxes = @embedFile("fixtures/jxl_patches_lossless_unsupported.jxl");

fn validate(data: []const u8, max_decoded_samples: ?u64) !jpegz.StrictValidationResult {
    var options = jpegz.jpegxl.default_options;
    if (max_decoded_samples) |n| options.max_decoded_samples = n;
    return jpegz.jpegxl.validate(std.testing.allocator, data, options);
}

fn hasCode(result: jpegz.StrictValidationResult, code: jpegz.FindingCode) bool {
    for (result.findings.items) |f| if (f.code == code) return true;
    return false;
}

test "JPEG XL depth: a clean file is DECODED; an unchecked part is named only when present" {
    if (!jpegz.facade.with_jxl) return error.SkipZigTest;
    {
        var r = try validate(clean, null);
        defer r.deinit(std.testing.allocator);
        try std.testing.expectEqual(jpegz.StrictVerdict.valid, r.verdict);
        try std.testing.expectEqual(@as(?bool, true), r.decode_complete);
        const depth = r.depth orelse return error.TestExpectedDepth;
        try std.testing.expectEqual(jpegz.DepthTier.decoded, depth.tier);
        try std.testing.expectEqual(@as(usize, 0), depth.unchecked.count());
    }
    {
        // The same image in a container with a jxll box: the level is not
        // checked against the codestream, so that part is named, alone.
        var r = try validate(level_box, null);
        defer r.deinit(std.testing.allocator);
        try std.testing.expectEqual(jpegz.StrictVerdict.valid, r.verdict);
        const depth = r.depth orelse return error.TestExpectedDepth;
        try std.testing.expectEqual(jpegz.DepthTier.decoded, depth.tier);
        try std.testing.expectEqual(@as(usize, 1), depth.unchecked.count());
        try std.testing.expect(depth.unchecked.contains(.JXL_VALIDATION_UNCHECKED_JXLL_LEVEL));
    }
}

test "JPEG XL depth: a budget stop with the frame's extent walked is BOUNDS; a frame cut short is HEADERS" {
    if (!jpegz.facade.with_jxl) return error.SkipZigTest;
    {
        // A budget of one sample: RESOURCE_LIMIT at the frame's start; the
        // intact frame's header, TOC and extent check, so BOUNDS.
        var r = try validate(clean, 1);
        defer r.deinit(std.testing.allocator);
        try std.testing.expectEqual(jpegz.StrictVerdict.indeterminate, r.verdict);
        try std.testing.expect(hasCode(r, .jxl_resource_limit));
        try std.testing.expectEqual(@as(?bool, false), r.decode_complete);
        try std.testing.expectEqual(jpegz.DepthTier.bounds, (r.depth orelse return error.TestExpectedDepth).tier);
    }
    {
        // The codestream cut 8 bytes short, inside its only frame: the
        // frame's header and TOC show it runs past the end, before any budget
        // applies. Truncated (CORRUPT); headers parsed, the frame neither
        // decoded nor bounded: HEADERS.
        var r = try validate(clean[0 .. clean.len - 8], null);
        defer r.deinit(std.testing.allocator);
        try std.testing.expectEqual(jpegz.StrictVerdict.corrupt, r.verdict);
        try std.testing.expect(hasCode(r, .jxl_truncated));
        try std.testing.expectEqual(@as(?bool, false), r.decode_complete);
        try std.testing.expectEqual(jpegz.DepthTier.headers, (r.depth orelse return error.TestExpectedDepth).tier);
    }
}

test "JPEG XL depth: bytes with no signature stop at NONE" {
    if (!jpegz.facade.with_jxl) return error.SkipZigTest;
    var r = try validate("not a JPEG XL file at all", null);
    defer r.deinit(std.testing.allocator);
    try std.testing.expectEqual(jpegz.DepthTier.none, (r.depth orelse return error.TestExpectedDepth).tier);
}

test "JPEG XL depth: Exif and XMP boxes are named as carried, not checked" {
    if (!jpegz.facade.with_jxl) return error.SkipZigTest;
    var r = try validate(boxes, null);
    defer r.deinit(std.testing.allocator);
    const depth = r.depth orelse return error.TestExpectedDepth;
    try std.testing.expectEqual(jpegz.DepthTier.decoded, depth.tier);
    try std.testing.expectEqual(@as(usize, 2), depth.unchecked.count());
    try std.testing.expect(depth.unchecked.contains(.JXL_VALIDATION_UNCHECKED_EXIF));
    try std.testing.expect(depth.unchecked.contains(.JXL_VALIDATION_UNCHECKED_XMP));
    try std.testing.expect(!depth.unchecked.contains(.JXL_VALIDATION_UNCHECKED_JUMBF));
}
