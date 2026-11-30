//! libjxlz's achieved-depth report (libjxlz c5b33238; reviewed by jpegz and
//! validate, 2026-11-30), mapped into jpegz's result.
//!
//! The report is trusted only when it agrees with itself and with the
//! leaf's other fields: the tier is DECODED exactly when the leaf says the
//! decode is complete, and no bit is set outside the parts this pin
//! defines. Otherwise the report is dropped, and a clean verdict becomes
//! indeterminate, as for other version skew: a contradictory leaf cannot
//! manufacture a clean result.

const std = @import("std");
const libjxlz = @import("libjxlz");
const fv = @import("facade_validation.zig");

pub const Mapped = union(enum) {
    depth: fv.ValidationDepth,
    inconsistent,
};

/// Every bit `fv.JxlUncheckedPart` defines, derived from the enum.
const known_mask: u64 = blk: {
    var mask: u64 = 0;
    for (std.enums.values(fv.JxlUncheckedPart)) |part| mask |= @as(u64, 1) << @intFromEnum(part);
    break :blk mask;
};

/// Map the leaf's tier (libjxlz's exhaustive tier enum, so a tier added at
/// a repin fails this switch's compile) and unchecked bits.
pub fn map(tier: anytype, bits: u64, decode_complete: bool) Mapped {
    if (bits & ~known_mask != 0) return .inconsistent;
    const t: fv.DepthTier = switch (tier) {
        .JXL_VALIDATION_DEPTH_NONE => .none,
        .JXL_VALIDATION_DEPTH_HEADERS => .headers,
        .JXL_VALIDATION_DEPTH_BOUNDS => .bounds,
        .JXL_VALIDATION_DEPTH_DECODED => .decoded,
    };
    if ((t == .decoded) != decode_complete) return .inconsistent;
    var unchecked = std.EnumSet(fv.JxlUncheckedPart).initEmpty();
    for (std.enums.values(fv.JxlUncheckedPart)) |part| {
        if (bits & (@as(u64, 1) << @intFromEnum(part)) != 0) unchecked.insert(part);
    }
    return .{ .depth = .{ .tier = t, .unchecked = unchecked } };
}

/// Record a mapped report in `result`: the depth, or for a contradictory
/// report none, with a clean verdict made indeterminate.
pub fn apply(result: *fv.StrictValidationResult, mapped: Mapped) void {
    switch (mapped) {
        .depth => |d| result.depth = d,
        .inconsistent => if (result.verdict == .valid) {
            result.verdict = .indeterminate;
        },
    }
}

test "a contradictory depth report cannot leave a clean verdict" {
    var clean: fv.StrictValidationResult = .{ .verdict = .valid, .format = .jpeg_xl };
    apply(&clean, .inconsistent);
    try std.testing.expectEqual(fv.StrictVerdict.indeterminate, clean.verdict);
    try std.testing.expect(clean.depth == null);
    var corrupt: fv.StrictValidationResult = .{ .verdict = .corrupt, .format = .jpeg_xl };
    apply(&corrupt, .inconsistent);
    try std.testing.expectEqual(fv.StrictVerdict.corrupt, corrupt.verdict);
    var ok: fv.StrictValidationResult = .{ .verdict = .valid, .format = .jpeg_xl };
    apply(&ok, .{ .depth = .{ .tier = .bounds, .unchecked = .initEmpty() } });
    try std.testing.expectEqual(fv.StrictVerdict.valid, ok.verdict);
    try std.testing.expectEqual(fv.DepthTier.bounds, ok.depth.?.tier);
}

test "the depth report maps when it agrees with itself, and is refused when it does not" {
    if (comptime !fv.with_jxl) return error.SkipZigTest;
    const Tier = libjxlz.ffi.decode.JxlValidationDepthTier;
    // jpegz's mask is libjxlz's, derived from the same enum.
    try std.testing.expectEqual(libjxlz.ffi.decode.unchecked_known_mask, known_mask);
    const exif: u64 = @as(u64, 1) << @intFromEnum(fv.JxlUncheckedPart.JXL_VALIDATION_UNCHECKED_EXIF);
    const ok = map(Tier.JXL_VALIDATION_DEPTH_BOUNDS, exif, false).depth;
    try std.testing.expectEqual(fv.DepthTier.bounds, ok.tier);
    try std.testing.expectEqual(@as(usize, 1), ok.unchecked.count());
    try std.testing.expect(ok.unchecked.contains(.JXL_VALIDATION_UNCHECKED_EXIF));
    try std.testing.expectEqual(fv.DepthTier.decoded, map(Tier.JXL_VALIDATION_DEPTH_DECODED, 0, true).depth.tier);
    // DECODED exactly when the decode is complete, both ways.
    try std.testing.expect(map(Tier.JXL_VALIDATION_DEPTH_DECODED, 0, false) == .inconsistent);
    try std.testing.expect(map(Tier.JXL_VALIDATION_DEPTH_HEADERS, 0, true) == .inconsistent);
    // A bit this pin does not define.
    try std.testing.expect(map(Tier.JXL_VALIDATION_DEPTH_HEADERS, @as(u64, 1) << 63, false) == .inconsistent);
}
