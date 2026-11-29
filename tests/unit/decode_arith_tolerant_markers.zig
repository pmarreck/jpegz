//! Tolerant decoding of arithmetic-coded frames at marker level (owner,
//! 2026-11-28: keep going), matching the Huffman paths (interval faults are
//! in decode_arith_tolerant.zig):
//! - extraneous bytes before a marker are reported and skipped on the SOF10
//!   path, as on every other DCT path (T.81 B.1.1.2);
//! - a DAC entry naming no valid destination (Tc > 1 or Tb > 3) is
//!   recorded and ignored, so the rest of the segment still applies;
//! - a SOF9 scan whose header names no valid table destination is
//!   recorded and skipped, leaving zero coefficients.
//! Strict decoding still fails on the DAC and SOS faults.

const std = @import("std");
const jpegz = @import("jpegz");

const baseline = @embedFile("fixtures/arith_baseline_16x16_rgb_420.jpg");
const progressive = @embedFile("fixtures/arith_progressive_16x16_rgb_420.jpg");

/// Offset of the first marker `code` in the header (segments from SOI up
/// to the first SOS).
fn marker(data: []const u8, code: u8) !usize {
    var pos: usize = 2;
    while (pos + 4 <= data.len) {
        if (data[pos] != 0xff) return error.TestMalformedFixture;
        const m = data[pos + 1];
        if (m == code) return pos;
        if (m == 0xda) break;
        pos += 2 + ((@as(usize, data[pos + 2]) << 8) | data[pos + 3]);
    }
    return error.TestMarkerNotFound;
}

fn decodeTolerant(allocator: std.mem.Allocator, data: []const u8, sink: *jpegz.FindingsSink) !jpegz.Image {
    return jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = sink });
}

/// The single FAIL among `items` (exact), checked against `code` and
/// `offset`.
fn expectOneFail(items: []const jpegz.Finding, code: jpegz.FindingCode, offset: u64) !void {
    var fails: usize = 0;
    for (items) |f| {
        if (f.severity != .fail) continue;
        fails += 1;
        try std.testing.expectEqual(code, f.code);
        try std.testing.expectEqual(@as(?u64, offset), f.offset);
        try std.testing.expect(f.offset_is_exact);
    }
    try std.testing.expectEqual(@as(usize, 1), fails);
}

test "SOF10: extraneous bytes before a marker are reported and skipped" {
    const allocator = std.testing.allocator;
    const at = try marker(progressive, 0xcc);
    const junk = [_]u8{ 0x12, 0x34, 0x56, 0x78, 0x9a };
    const data = try std.mem.concat(allocator, u8, &.{ progressive[0..at], &junk, progressive[at..] });
    defer allocator.free(data);

    var pristine = try jpegz.decode(allocator, progressive);
    defer pristine.deinit(allocator);
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try decodeTolerant(allocator, data, &sink);
    defer image.deinit(allocator);
    try std.testing.expectEqualSlices(u8, pristine.pixels, image.pixels);

    var warned = false;
    for (sink.items()) |f| {
        try std.testing.expect(f.severity != .fail);
        if (f.code == .extraneous_bytes_before_marker) {
            try std.testing.expectEqual(@as(?u64, at), f.offset);
            warned = true;
        }
    }
    try std.testing.expect(warned);
}

test "SOF9: a DAC entry naming no valid destination is recorded and ignored" {
    const allocator = std.testing.allocator;
    const dac = try marker(baseline, 0xcc);
    var pristine = try jpegz.decode(allocator, baseline);
    defer pristine.deinit(allocator);
    // Entries start after FF CC Ls: (Tc/Tb, Cs) pairs. The fixture's four
    // entries hold the T.81 defaults, so ignoring one leaves the picture.
    // Entry 1 (AC 0) gets Tb = 13; entry 2 (DC 1) gets Tc = 2.
    for ([_]struct { entry: usize, byte: u8 }{ .{ .entry = 1, .byte = 0x1d }, .{ .entry = 2, .byte = 0x21 } }) |case| {
        const at = dac + 4 + 2 * case.entry;
        const data = try allocator.dupe(u8, baseline);
        defer allocator.free(data);
        data[at] = case.byte;

        try std.testing.expectError(error.InvalidMarker, jpegz.decode(allocator, data));
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var image = try decodeTolerant(allocator, data, &sink);
        defer image.deinit(allocator);
        try std.testing.expectEqualSlices(u8, pristine.pixels, image.pixels);
        try expectOneFail(sink.items(), .arithmetic_table_corrupt, at);

        // Validation's marker walk names the same byte.
        var report = try jpegz.validate(allocator, data);
        defer report.deinit(allocator);
        try expectOneFail(report.findings.items, .arithmetic_table_corrupt, at);
    }
}

test "SOF9: a scan naming no valid table destination is skipped, leaving zero coefficients" {
    const allocator = std.testing.allocator;
    const sos = try marker(baseline, 0xda);
    // FF DA Ls Ns, then (Cs, Td/Ta) per component: component j's Td/Ta
    // byte is at SOS + 6 + 2j; this is component 3's (j = 2).
    const at = sos + 6 + 2 * 2;
    const data = try allocator.dupe(u8, baseline);
    defer allocator.free(data);
    try std.testing.expectEqual(@as(u8, 3), data[at - 1]);
    data[at] = 0xa8; // Td = 10, Ta = 8 (T.81 Table B.3: 0..3)

    if (jpegz.decode(allocator, data)) |img| {
        var i = img;
        i.deinit(allocator);
        return error.TestExpectedStrictFailure;
    } else |_| {}
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try decodeTolerant(allocator, data, &sink);
    defer image.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 16), image.width);
    for (image.pixels) |p| try std.testing.expectEqual(@as(u8, 128), p);

    // The decoder names the fault as validation's marker walk does.
    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    var walk_fail: ?jpegz.Finding = null;
    for (report.findings.items) |f| if (f.severity == .fail) {
        try std.testing.expect(walk_fail == null);
        walk_fail = f;
    };
    try std.testing.expect(walk_fail != null);
    try expectOneFail(sink.items(), walk_fail.?.code, walk_fail.?.offset.?);
}
