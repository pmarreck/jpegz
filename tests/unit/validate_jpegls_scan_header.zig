//! JPEG-LS scan header faults (validate, 2026-11-29): each is named at the
//! field the others contradict (T.87 C.2.3: Ls = 6 + 2*Ns; A.2: ILV 0 codes
//! one component per scan), and a scan whose header is invalid is skipped,
//! so the other scans of the frame decode and are judged.
//!
//! Base: the T.87 conformance stream t8c0e0.jls (CharLS test data), 256x256,
//! three components coded by three ILV 0 scans. Each case damages scan 2's
//! header (SOS at 33561: Ls at 33563, Ns at 33565, Cs at 33566). Oracles:
//! the intact stream's decode (components 1 and 3 exactly), and validate's
//! table of codes and offsets.

const std = @import("std");
const jpegz = @import("jpegz");
const conformance = @import("jpegls_conformance");

const Case = struct {
    name: []const u8,
    at: usize,
    old: u8,
    new: u8,
    code: jpegz.FindingCode,
    offset: u64,
    exact: bool,
};

const cases = [_]Case{
    .{ .name = "Cs undeclared", .at = 33566, .old = 2, .new = 9, .code = .sos_component_mismatch, .offset = 33566, .exact = false },
    .{ .name = "Cs already coded", .at = 33566, .old = 2, .new = 1, .code = .sos_component_mismatch, .offset = 33566, .exact = true },
    .{ .name = "Ns 0", .at = 33565, .old = 1, .new = 0, .code = .sos_component_mismatch, .offset = 33565, .exact = true },
    .{ .name = "Ns 5", .at = 33565, .old = 1, .new = 5, .code = .sos_component_mismatch, .offset = 33565, .exact = true },
    // Ls 8 fits Ns = 1, as ILV 0 requires: Ns is the byte the others contradict.
    .{ .name = "Ns 2", .at = 33565, .old = 1, .new = 2, .code = .sos_component_mismatch, .offset = 33565, .exact = true },
    .{ .name = "Ls 4", .at = 33564, .old = 8, .new = 4, .code = .bad_marker_length, .offset = 33563, .exact = true },
    // Ls 51208 runs past scan 2's data into scan 3's: named at Ls, before
    // any entropy data is read, and scan 3 is still found.
    .{ .name = "Ls 51208", .at = 33563, .old = 0, .new = 200, .code = .bad_marker_length, .offset = 33563, .exact = true },
};

fn sample(image: jpegz.Image, c: usize, i: usize) u8 {
    return image.pixels[i * image.channels + c];
}

/// One finding, FAIL, with the expected code, offset and exactness.
fn expectOnly(items: []const jpegz.Finding, code: jpegz.FindingCode, offset: u64, exact: bool) !void {
    if (items.len != 1) {
        for (items) |f| std.debug.print("  {s} {s} @{?d}: {s}\n", .{ @tagName(f.severity), @tagName(f.code), f.offset, f.detail orelse "" });
        return error.TestExpectedOneFinding;
    }
    try std.testing.expectEqual(jpegz.Severity.fail, items[0].severity);
    try std.testing.expectEqual(code, items[0].code);
    try std.testing.expectEqual(@as(?u64, offset), items[0].offset);
    try std.testing.expectEqual(exact, items[0].offset_is_exact);
}

/// Validation names the fault and still decodes the other scans; a
/// tolerant decode records the same finding and returns components 1 and
/// 3 exactly, with component 2 zero. Strict decoding fails.
fn expectSkipped(data: []const u8, code: jpegz.FindingCode, offset: u64, exact: bool) !void {
    const allocator = std.testing.allocator;
    var pristine = try jpegz.decode(allocator, conformance.t8c0e0);
    defer pristine.deinit(allocator);

    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    try expectOnly(report.findings.items, code, offset, exact);
    try std.testing.expect(report.codec_check == .decoded);

    if (jpegz.decode(allocator, data)) |img| {
        var i = img;
        i.deinit(allocator);
        return error.TestExpectedStrictFailure;
    } else |_| {}
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    try expectOnly(sink.items(), code, offset, exact);
    try std.testing.expectEqual(pristine.width, image.width);
    try std.testing.expectEqual(pristine.channels, image.channels);
    for (0..@as(usize, image.width) * image.height) |i| {
        try std.testing.expectEqual(sample(pristine, 0, i), sample(image, 0, i));
        try std.testing.expectEqual(@as(u8, 0), sample(image, 1, i));
        try std.testing.expectEqual(sample(pristine, 2, i), sample(image, 2, i));
    }
}

test "JPEG-LS scan 2 header faults: named at the contradicted field, scan skipped, components 1 and 3 exact" {
    if (!conformance.available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    for (cases) |c| {
        const data = try allocator.dupe(u8, conformance.t8c0e0);
        defer allocator.free(data);
        try std.testing.expectEqual(c.old, data[c.at]);
        data[c.at] = c.new;
        expectSkipped(data, c.code, c.offset, c.exact) catch |err| {
            std.debug.print("case {s}\n", .{c.name});
            return err;
        };
    }
}

/// t8c0e0 with scan 2's header replaced by one with Ns = 2 and Ls = 10
/// (selectors 2 and `cs2`), consistent in size, ILV 0. Later offsets
/// shift by 2.
fn twoComponentScan2(allocator: std.mem.Allocator, cs2: u8) ![]u8 {
    const src = conformance.t8c0e0;
    const sos = 33561;
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xDA, 0, 8, 1, 2, 0 }, src[sos..][0..7]);
    var out = try allocator.alloc(u8, src.len + 2);
    @memcpy(out[0..sos], src[0..sos]);
    const header = [_]u8{ 0xFF, 0xDA, 0, 10, 2, 2, 0, cs2, 0 };
    @memcpy(out[sos..][0..header.len], &header);
    // NEAR, ILV and Pt, then the scan's data, unchanged.
    @memcpy(out[sos + header.len ..], src[sos + 7 ..]);
    return out;
}

test "JPEG-LS ILV 0 with Ns = 2: named at the ILV byte, not exactly; a selector repeated within the scan comes first" {
    if (!conformance.available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    {
        // Selectors 2 and 3, ILV 0: the header agrees with itself, so the ILV
        // byte (NEAR at 33570, ILV at 33571) is named, not exactly.
        const data = try twoComponentScan2(allocator, 3);
        defer allocator.free(data);
        try std.testing.expectEqual(@as(u8, 0), data[33571]);
        try expectSkipped(data, .sos_component_mismatch, 33571, false);
    }
    {
        // Selectors 2 and 2: the repeat, at the second selector, exactly.
        const data = try twoComponentScan2(allocator, 2);
        defer allocator.free(data);
        try expectSkipped(data, .sos_component_mismatch, 33568, true);
    }
}

test "JPEG-LS: when every scan's header is invalid, the FAIL blocks the codec check as before" {
    const allocator = std.testing.allocator;
    // One scan (SOS at 15, Ns at 19); Ns 1 -> 0.
    var data = @embedFile("fixtures/jpegls_4x4_gray8.jls").*;
    try std.testing.expectEqual(@as(u8, 1), data[19]);
    data[19] = 0;
    var report = try jpegz.validate(allocator, &data);
    defer report.deinit(allocator);
    try expectOnly(report.findings.items, .sos_component_mismatch, 19, true);
    try std.testing.expect(report.codec_check == .not_run);
    // A tolerant decode records the fault and, with no scan left, fails.
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    try std.testing.expectError(error.InvalidMarker, jpegz.decodeWithOptions(allocator, &data, .{ .lenient = true, .findings_sink = &sink }));
    try expectOnly(sink.items(), .sos_component_mismatch, 19, true);
}
