//! Progressive scans with invalid headers (owner, 2026-11-28: "If it is
//! possible to record an error and try to parse past it, I think we should.
//! The more information about a file, the better."). The marker walk records
//! the header fault; the codec check skips that scan and judges the rest. A
//! later AC refinement of coefficients the skipped scan sets cannot be
//! decoded in step (its bit count depends on them), so it is skipped too and
//! reported as not judged (INFO 76 scan_not_judged). Strict decodes keep
//! failing at the scan; tolerant ones skip it too (validate_tolerant_decode.zig).

const std = @import("std");
const jpegz = @import("jpegz");

const refines_skipped = "scan not judged: it refines coefficients that a skipped scan sets";
const follows_length = "scan not judged: it follows a skipped scan whose SOS length is not 6 + 2*Ns";

/// SOS marker offsets in file order. A stuffed entropy byte is never
/// followed by 0xDA, so a plain search finds exactly the markers.
fn sosOffsets(data: []const u8, out: []usize) usize {
    var n: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, data, from, &.{ 0xff, 0xda })) |at| : (from = at + 2) {
        out[n] = at;
        n += 1;
    }
    return n;
}

fn countSeverity(report: jpegz.ValidationReport, severity: jpegz.Severity) usize {
    var n: usize = 0;
    for (report.findings.items) |f| n += @intFromBool(f.severity == severity);
    return n;
}

/// One INFO scan_not_judged (76) finding with `detail`, exact at each of
/// `at`, and no other; no INFO unknown_marker either.
fn expectNotJudged(report: jpegz.ValidationReport, at: []const usize, detail: []const u8) !void {
    var seen: usize = 0;
    for (report.findings.items) |f| {
        try std.testing.expect(f.code != .unknown_marker);
        if (f.code != .scan_not_judged) continue;
        try std.testing.expectEqual(jpegz.Severity.info, f.severity);
        try std.testing.expect(f.offset_is_exact);
        try std.testing.expectEqualStrings(detail, f.detail.?);
        try std.testing.expect(std.mem.indexOfScalar(usize, at, @intCast(f.offset.?)) != null);
        seen += 1;
    }
    try std.testing.expectEqual(at.len, seen);
}

fn expectFinding(report: jpegz.ValidationReport, code: jpegz.FindingCode, severity: jpegz.Severity, at: usize) !void {
    for (report.findings.items) |f| {
        if (f.code == code and f.severity == severity and f.offset == at and f.offset_is_exact) return;
    }
    for (report.findings.items) |f| std.debug.print("  got {t} {t} @{?d}\n", .{ f.severity, f.code, f.offset });
    std.debug.print("expected {t} {t} @{d}\n", .{ severity, code, at });
    return error.TestExpectedFinding;
}

/// A fixture and one single-byte entropy fault in a scan after scan 4 that
/// refines nothing scan 4 sets (found by mutation; see the commit).
const Fixture = struct { name: []const u8, data: []const u8, pin_scan: usize, entropy_pin: usize, pin_xor: u8, pin_code: jpegz.FindingCode, pin_at: usize };

test "an invalid progressive scan header is recorded, the scan skipped, and the rest of the file judged" {
    const allocator = std.testing.allocator;
    // Both fixtures code ten scans in the same order: DC first; Y 1..5;
    // Cr 1..63; Cb 1..63; Y 6..63; Y 1..63 refining; DC refining; Cr, Cb and
    // Y 1..63 refining.
    for ([_]Fixture{
        .{ .name = "Huffman", .data = @embedFile("fixtures/huffman_restart_32x32_rgb420_progressive_1b.jpg"), .pin_scan = 7, .entropy_pin = 726, .pin_xor = 0x01, .pin_code = .entropy_padding_not_ones, .pin_at = 726 },
        .{ .name = "arithmetic", .data = @embedFile("fixtures/arith_restart_32x32_rgb420_progressive_1b.jpg"), .pin_scan = 8, .entropy_pin = 611, .pin_xor = 0x01, .pin_code = .extraneous_bytes_before_marker, .pin_at = 614 },
    }) |fx| {
        errdefer std.debug.print("fixture {s}\n", .{fx.name});
        var sos: [16]usize = undefined;
        try std.testing.expectEqual(@as(usize, 10), sosOffsets(fx.data, &sos));
        // Scan 4 (Y 6..63) names AC table 5, which T.81 Table B.3 does not
        // define: FAIL 75 at its Td/Ta byte.
        const tdta = sos[4] + 6;
        try std.testing.expectEqual(@as(u8, 0x00), fx.data[tdta]);
        const bad_header = try allocator.dupe(u8, fx.data);
        defer allocator.free(bad_header);
        bad_header[tdta] = 0x05;

        var report = try jpegz.validate(allocator, bad_header);
        defer report.deinit(allocator);
        try expectFinding(report, .sos_table_selector_invalid, .fail, tdta);
        try std.testing.expectEqual(@as(usize, 1), countSeverity(report, .fail));
        // The two Y refinements over 1..63 (scans 5 and 9) refine what scan 4
        // sets; the DC, Cr and Cb refinements are judged.
        try expectNotJudged(report, &.{ sos[5], sos[9] }, refines_skipped);
        try std.testing.expect(report.codec_check == .decoded);

        // Entropy damage in a later scan (the Cr or Cb refinement) is found
        // exactly where it is found without the header fault.
        const both = try allocator.dupe(u8, bad_header);
        defer allocator.free(both);
        // Entropy starts after the 10-byte one-component SOS segment.
        try std.testing.expect(fx.entropy_pin >= sos[fx.pin_scan] + 10 and fx.entropy_pin < sos[fx.pin_scan + 1]);
        both[fx.entropy_pin] ^= fx.pin_xor;
        const pin_only = try allocator.dupe(u8, fx.data);
        defer allocator.free(pin_only);
        pin_only[fx.entropy_pin] ^= fx.pin_xor;
        var pin_report = try jpegz.validate(allocator, pin_only);
        defer pin_report.deinit(allocator);
        try expectFinding(pin_report, fx.pin_code, .fail, fx.pin_at);
        var both_report = try jpegz.validate(allocator, both);
        defer both_report.deinit(allocator);
        try expectFinding(both_report, .sos_table_selector_invalid, .fail, tdta);
        try expectFinding(both_report, fx.pin_code, .fail, fx.pin_at);
        try expectNotJudged(both_report, &.{ sos[5], sos[9] }, refines_skipped);

        // A strict decode still stops at the invalid scan; tolerant decoding
        // skips it too (validate_tolerant_decode.zig).
        try std.testing.expectError(error.InvalidMarker, jpegz.decode(allocator, bad_header));
    }
}

test "a progressive SOS length other than 6 + 2*Ns leaves later history and AC refinements unjudged" {
    // A length past the real header makes the marker walk, and the codec
    // check after it, resume beyond the next scans, which are never seen.
    // Whatever they set is unknown, so no later AC refinement is decoded
    // (decoding one in step with coefficients it cannot see reported a false
    // entropy fault) and no later scan's history is judged (one missed a
    // swallowed scan and reported its own "no scan has coded it" FAIL).
    // Single-byte mutants from the 5,000-file sweep.
    const allocator = std.testing.allocator;
    const Case = struct { name: []const u8, data: []const u8, scan: usize, ls: u8, long_ls: u8, unjudged: []const usize };
    for ([_]Case{
        // Scan 5 (Y 1..63 refining) declares Ls = 121: the walk resumes at
        // scan 8, past the DC and Cr refinements.
        .{ .name = "12-bit Huffman", .data = @embedFile("fixtures/progressive_16x16_rgb12_440.jpg"), .scan = 5, .ls = 8, .long_ls = 0x79, .unjudged = &.{ 8, 9 } },
        // Scan 0 (DC first) declares Ls = 76: the walk resumes at scan 4,
        // past the Y 1..5, Cr and Cb first scans.
        .{ .name = "arithmetic", .data = @embedFile("fixtures/arith_progressive_16x16_rgb_440.jpg"), .scan = 0, .ls = 12, .long_ls = 0x4c, .unjudged = &.{ 5, 7, 8, 9 } },
    }) |c| {
        errdefer std.debug.print("fixture {s}\n", .{c.name});
        var sos: [16]usize = undefined;
        try std.testing.expectEqual(@as(usize, 10), sosOffsets(c.data, &sos));
        try std.testing.expectEqual(c.ls, c.data[sos[c.scan] + 3]);
        const data = try allocator.dupe(u8, c.data);
        defer allocator.free(data);
        data[sos[c.scan] + 3] = c.long_ls;
        var report = try jpegz.validate(allocator, data);
        defer report.deinit(allocator);
        try expectFinding(report, .bad_marker_length, .fail, sos[c.scan] + 2);
        try std.testing.expectEqual(@as(usize, 1), countSeverity(report, .fail));
        var at: [10]usize = undefined;
        for (c.unjudged, 0..) |i, k| at[k] = sos[i];
        try expectNotJudged(report, at[0..c.unjudged.len], follows_length);
    }
}

test "an invalid sequential scan header is recorded, the scan skipped, and the rest of the frame judged" {
    // A sequential scan has no history: skipping one leaves only its own
    // components undecoded. Coverage ("every component coded once") is not
    // judged after a skip, since it would rest on the skipped header.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/seq_16x16_3scan.jpg"); // Y, Cb, Cr scans
    var sos: [16]usize = undefined;
    try std.testing.expectEqual(@as(usize, 3), sosOffsets(fixture, &sos));
    const Case = struct { bad: usize, pin: usize, pin_xor: u8, pin_at: usize };
    for ([_]Case{
        // The Cb scan names DC and AC table 5; damage in the Cr scan after it.
        .{ .bad = 1, .pin = 671, .pin_xor = 0x10, .pin_at = 672 },
        // The first scan is the invalid one; damage in the Cb scan.
        .{ .bad = 0, .pin = 660, .pin_xor = 0x01, .pin_at = 660 },
    }) |c| {
        errdefer std.debug.print("invalid scan {d}\n", .{c.bad});
        const tdta = sos[c.bad] + 6;
        const bad_header = try allocator.dupe(u8, fixture);
        defer allocator.free(bad_header);
        bad_header[tdta] = 0x55;
        var report = try jpegz.validate(allocator, bad_header);
        defer report.deinit(allocator);
        try expectFinding(report, .sos_table_selector_invalid, .fail, tdta);
        try std.testing.expectEqual(@as(usize, 1), countSeverity(report, .fail));
        try std.testing.expect(report.codec_check == .decoded);
        try expectNotJudged(report, &.{}, "");

        const pin_only = try allocator.dupe(u8, fixture);
        defer allocator.free(pin_only);
        pin_only[c.pin] ^= c.pin_xor;
        var pin_report = try jpegz.validate(allocator, pin_only);
        defer pin_report.deinit(allocator);
        try expectFinding(pin_report, .entropy_padding_not_ones, .fail, c.pin_at);
        const both = try allocator.dupe(u8, bad_header);
        defer allocator.free(both);
        both[c.pin] ^= c.pin_xor;
        var both_report = try jpegz.validate(allocator, both);
        defer both_report.deinit(allocator);
        try expectFinding(both_report, .sos_table_selector_invalid, .fail, tdta);
        try expectFinding(both_report, .entropy_padding_not_ones, .fail, c.pin_at);
        try std.testing.expectError(error.InvalidMarker, jpegz.decode(allocator, bad_header));
    }

    // An invalid copy of the Cr scan after complete coverage keeps its one
    // FAIL; the post-coverage check does not count it again.
    const eoi = fixture.len - 2;
    const extra = try std.mem.concat(allocator, u8, &.{ fixture[0..eoi], fixture[sos[2]..eoi], fixture[eoi..] });
    defer allocator.free(extra);
    const extra_tdta = eoi + 6;
    extra[extra_tdta] = 0x55;
    var extra_report = try jpegz.validate(allocator, extra);
    defer extra_report.deinit(allocator);
    try expectFinding(extra_report, .sos_table_selector_invalid, .fail, extra_tdta);
    try std.testing.expectEqual(@as(usize, 1), countSeverity(extra_report, .fail));
    try std.testing.expect(extra_report.codec_check == .decoded);

    // A frame whose only scan is invalid has nothing to decode past: its
    // FAIL blocks the codec check as before.
    const single = @embedFile("fixtures/baseline_2x2_rgb.jpg");
    var one: [16]usize = undefined;
    try std.testing.expectEqual(@as(usize, 1), sosOffsets(single, &one));
    const lone = try allocator.dupe(u8, single);
    defer allocator.free(lone);
    lone[one[0] + 6] = 0x55;
    var lone_report = try jpegz.validate(allocator, lone);
    defer lone_report.deinit(allocator);
    try expectFinding(lone_report, .sos_table_selector_invalid, .fail, one[0] + 6);
    try std.testing.expect(lone_report.codec_check == .not_run);
}
