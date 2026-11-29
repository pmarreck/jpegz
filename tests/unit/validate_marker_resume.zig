//! Validation parses past a damaged marker start (owner, 2026-11-28: "we
//! need to parse everything parseable"). The marker walk used to stop at the
//! first byte that should have been 0xFF; it now records bad_marker_length
//! and resumes at the next marker, as libjpeg and the decoders do, so the
//! rest of the file is judged. A walk that lands in the entropy data of a
//! scan whose header was lost passes its RSTs: one damage, one finding.

const std = @import("std");
const jpegz = @import("jpegz");
const h = @import("tolerant_helpers.zig");

fn count(items: []const jpegz.Finding, code: jpegz.FindingCode) usize {
    var n: usize = 0;
    for (items) |f| n += @intFromBool(f.code == code);
    return n;
}

/// The offset of the first marker `m` (0xFF then `m`) in `data`.
fn markerAt(data: []const u8, m: u8) usize {
    return std.mem.indexOf(u8, data, &.{ 0xff, m }).?;
}

test "validation records a damaged marker start and judges the rest of the file" {
    // Three junk bytes between APP0 and the first DQT, and a damaged
    // restart interval in the scan. Both are reported: the walk resumed
    // and the codec check ran.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/baseline_128x128_dri4.jpg");
    // Damage the interval in the well-formed file (the helpers walk its
    // markers), then insert the junk before the DQT, ahead of the scan.
    const span = h.interval(fixture, h.Parsed.of(fixture).scans[0].entropy, 20);
    const damaged = try h.splice(allocator, fixture, span, &.{ 0xff, 0x00, 0xff, 0x00 });
    defer allocator.free(damaged);
    const dqt = markerAt(damaged, 0xdb);
    const data = try std.mem.concat(allocator, u8, &.{ damaged[0..dqt], &.{ 0x12, 0x34, 0x56 }, damaged[dqt..] });
    defer allocator.free(data);
    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    errdefer for (report.findings.items) |f| std.debug.print("  {t} {?d} {s}\n", .{ f.code, f.offset, f.detail orelse "" });
    try std.testing.expect(!report.isValid());
    try std.testing.expectEqual(@as(usize, 1), count(report.findings.items, .bad_marker_length));
    for (report.findings.items) |f| if (f.code == .bad_marker_length) try std.testing.expectEqual(@as(?u64, dqt), f.offset);
    try std.testing.expectEqual(@as(usize, 1), count(report.findings.items, .entropy_decode_invalid));
    for (report.findings.items) |f| if (f.code == .entropy_decode_invalid) try std.testing.expectEqual(@as(?u64, span[0] + 3), f.offset);
}

test "a walk that lands in a scan's entropy data is one finding, not one per restart interval" {
    // The second scan's SOS marker byte becomes 0x30, a reserved marker with
    // a length, so the walk takes the scan header for an unknown segment and
    // lands inside its entropy data, among 64 one-block restart intervals
    // (a mutant in the corpus does this). The walk and the decoders pass the
    // RSTs to the next segment marker: one bad_marker_length and at most one
    // extraneous-bytes WARN, where each RST used to add one of each.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/huffman_restart_64x64_rgb420_progressive_1b.jpg");
    const p = h.Parsed.of(fixture);
    const sos = blk: {
        // The SOS marker before the scan's entropy data.
        var at = p.scans[1].entropy - 1;
        while (!(fixture[at] == 0xff and fixture[at + 1] == 0xda)) at -= 1;
        break :blk at;
    };
    const data = try allocator.dupe(u8, fixture);
    defer allocator.free(data);
    data[sos + 1] = 0x30;
    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    errdefer for (report.findings.items) |f| std.debug.print("  {t} {?d} {s}\n", .{ f.code, f.offset, f.detail orelse "" });
    try std.testing.expect(!report.isValid());
    try std.testing.expectEqual(@as(usize, 1), count(report.findings.items, .bad_marker_length));
    try std.testing.expect(count(report.findings.items, .extraneous_bytes_before_marker) <= 1);
}
