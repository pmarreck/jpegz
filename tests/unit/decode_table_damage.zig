//! A damaged Huffman table, told apart from other damage (owner,
//! 2026-11-28). One damaged table fails nearly every restart interval, and
//! tolerant decoding would report each. A scan stops only on evidence: an
//! edit to one table that makes the failing intervals decode cleanly (a
//! repair search, table_repair.zig), or failures persisting over at least 16
//! intervals and 16 KiB. A burst of damage over many small intervals meets
//! neither, so decoding goes on past it.
//!
//! The faults of a damaged table often surface while another table is read,
//! so these tests check that the search names the damaged one, DC or AC,
//! and its byte.

const std = @import("std");
const jpegz = @import("jpegz");
const h = @import("tolerant_helpers.zig");

/// The table whose Tc/Th byte is `tcth` in `data`: that byte, its last
/// symbol, and where the `nth` table with that Tc/Th holds `symbol`.
const Entry = struct { begin: usize, end: usize, at: usize, index: usize };

fn entry(data: []const u8, tcth: u8, symbol: u8, nth: usize) Entry {
    var pos: usize = 2;
    var seen: usize = 0;
    while (pos + 4 <= data.len) {
        const len = (@as(usize, data[pos + 2]) << 8) | data[pos + 3];
        if (data[pos + 1] == 0xc4) {
            var q = pos + 4;
            while (q < pos + 2 + len) {
                var total: usize = 0;
                for (data[q + 1 .. q + 17]) |n| total += n;
                if (data[q] == tcth) {
                    seen += 1;
                    if (seen == nth) {
                        const index = std.mem.indexOfScalar(u8, data[q + 17 .. q + 17 + total], symbol).?;
                        return .{ .begin = q, .end = q + 16 + total, .at = q + 17 + index, .index = index };
                    }
                }
                q += 17 + total;
            }
        }
        const sos = data[pos + 1] == 0xda;
        pos += 2 + len;
        // A scan's entropy data runs to the next marker that is not an RST.
        if (sos) while (!(data[pos] == 0xff and data[pos + 1] != 0 and (data[pos + 1] < 0xd0 or data[pos + 1] > 0xd7))) {
            pos += 1;
        };
    }
    unreachable;
}

fn decodeFindings(allocator: std.mem.Allocator, data: []const u8, sink: *jpegz.FindingsSink) !void {
    if (jpegz.decode(allocator, data)) |img| {
        var i = img;
        i.deinit(allocator);
        return error.TestExpectedStrictFailure;
    } else |_| {}
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = sink });
    image.deinit(allocator);
}

/// The one "decoding stopped" finding in `items`, or null.
fn stopFinding(items: []const jpegz.Finding) !?jpegz.Finding {
    var found: ?jpegz.Finding = null;
    for (items) |f| if (f.code == .huffman_table_corrupt and std.mem.startsWith(u8, f.detail orelse "", "decoding stopped")) {
        try std.testing.expect(found == null);
        try std.testing.expectEqual(jpegz.Severity.fail, f.severity);
        try std.testing.expect(!f.offset_is_exact);
        found = f;
    };
    return found;
}

fn dupeWith(allocator: std.mem.Allocator, data: []const u8, at: usize, value: u8) ![]u8 {
    const out = try allocator.dupe(u8, data);
    out[at] = value;
    return out;
}

test "damage to an AC table: the repair search names the table, the byte and the value" {
    // The luma AC table's EOB symbol becomes 0x0B, category 11, past 10
    // for 8-bit samples: every interval's first luma block faults (58).
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/baseline_128x128_dri4.jpg"); // 64 intervals
    const e = entry(fixture, 0x10, 0x00, 1);
    const data = try dupeWith(allocator, fixture, e.at, 0x0b);
    defer allocator.free(data);
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    try decodeFindings(allocator, data, &sink);
    var overflows: usize = 0;
    for (sink.items()) |f| overflows += @intFromBool(f.code == .dct_coefficient_overflow);
    try std.testing.expectEqual(@as(usize, 16), overflows); // then the scan stops
    var buf: [512]u8 = undefined;
    const want = try std.fmt.bufPrint(&buf, "decoding stopped: 16 of the last 16 restart intervals did not decode correctly, and one edit to canonical Huffman table AC 0 (bytes {d} to {d}) makes the 16 sampled failing intervals decode cleanly: reading byte {d} (symbol {d}) as 0x00 instead of 0x0B; with it, 63 of the scan's 63 intervals that end in an RST decode cleanly; damage to that table hypothesized; faults surfaced while reading AC 0: 16", .{ e.begin, e.end, e.at, e.index });
    const f = (try stopFinding(sink.items())) orelse return error.TestExpectedStopFinding;
    try std.testing.expectEqual(@as(?u64, e.at), f.offset);
    try std.testing.expectEqualStrings(want, f.detail.?);
}

test "damage to a DC table is told apart from the AC table where its faults surface" {
    // The luma DC table's category-3 symbol becomes 1: each such
    // difference reads two bits too few, and the decoder, out of step,
    // mostly faults later on AC codes. Dozens of edits decode the sampled
    // failing intervals; only one byte's edit decodes the whole scan, and
    // the search names DC 0 and that byte, with every value that fits (the
    // true one, 0x03, among them), in the tolerant decode and in validation
    // alike. (Category 3 read as 4 is not attributable: an AC edit also
    // leaves a valid file; see the next test.)
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/baseline_128x128_dri4.jpg");
    const e = entry(fixture, 0x00, 0x03, 1);
    const data = try dupeWith(allocator, fixture, e.at, 0x01);
    defer allocator.free(data);
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    try decodeFindings(allocator, data, &sink);
    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    var buf: [256]u8 = undefined;
    const names = try std.fmt.bufPrint(&buf, "one edit to canonical Huffman table DC 0 (bytes {d} to {d})", .{ e.begin, e.end });
    var buf2: [128]u8 = undefined;
    const reads = try std.fmt.bufPrint(&buf2, "reading byte {d} (symbol {d}) as ", .{ e.at, e.index });
    for ([_][]const jpegz.Finding{ sink.items(), report.findings.items }, 0..) |items, which| {
        errdefer std.debug.print("{s}\n", .{if (which == 0) "decode" else "validate"});
        const f = (try stopFinding(items)) orelse return error.TestExpectedStopFinding;
        const d = f.detail.?;
        try std.testing.expectEqual(@as(?u64, e.at), f.offset);
        try std.testing.expect(std.mem.indexOf(u8, d, names) != null);
        const at = std.mem.indexOf(u8, d, reads).? + reads.len;
        const values = d[at..std.mem.indexOfPos(u8, d, at, " instead of 0x01;").?];
        try std.testing.expect(std.mem.indexOf(u8, values, "0x03") != null);
        try std.testing.expect(std.mem.indexOf(u8, d, "; with it, 63 of the scan's 63 intervals that end in an RST decode cleanly; damage to that table hypothesized (") != null);
        try std.testing.expect(std.mem.indexOf(u8, d, " other passing edits fit fewer)") != null);
        // The faults themselves surfaced while an AC table was read.
        const surfaced = d[std.mem.indexOf(u8, d, "; faults surfaced while reading ").?..];
        try std.testing.expect(std.mem.indexOf(u8, surfaced, " AC 0: ") != null);
    }
}

test "two swapped AC symbols: validation names the table and a swapped byte" {
    // EOB and symbol 0x01 trade places in the luma AC table, damage the
    // marker walk accepts. In this smooth picture the sampled intervals use
    // only one of the two codes, so one byte's edit explains them as well
    // as the swap does; either way the table and a damaged byte are named.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/baseline_128x128_dri4.jpg");
    const eob = entry(fixture, 0x10, 0x00, 1);
    const one = entry(fixture, 0x10, 0x01, 1);
    const data = try allocator.dupe(u8, fixture);
    defer allocator.free(data);
    std.mem.swap(u8, &data[eob.at], &data[one.at]);
    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    try std.testing.expect(!report.isValid());
    const f = (try stopFinding(report.findings.items)) orelse return error.TestExpectedStopFinding;
    var buf: [128]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, f.detail.?, try std.fmt.bufPrint(&buf, "canonical Huffman table AC 0 (bytes {d} to {d})", .{ eob.begin, eob.end })) != null);
    try std.testing.expect(f.offset.? == eob.at or f.offset.? == one.at);
}

test "repairs to two tables that both leave a valid file: both are named, neither is claimed" {
    // In this smooth picture, damage to DC 0's category 3 can be undone by
    // trading AC 0's codes for 0x01 and 0x02 instead: every interval then
    // decodes, and jpegz and libjpeg-turbo accept the file (to other
    // pixels). The bytes cannot tell which table is damaged, and the
    // finding says so. Cases: corruption-reader jpeg_huffman_swap (master
    // 0x6a7065677a) rounds 108 (categories 3 and 6 trade codes) and 152 (3
    // and 4), and category 3 read as 4. The search used to name AC 0 alone
    // in the first two (in round 108 it never tried the true swap, since
    // one of its entries is not read before the first fault) and DC 0
    // alone in the third.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/baseline_128x128_dri4.jpg");
    const three = entry(fixture, 0x00, 3, 1);
    const c = entry(fixture, 0x10, 0x01, 1);
    const d = entry(fixture, 0x10, 0x02, 1);
    const Case = struct { other: u8, swap: bool };
    for ([_]Case{ .{ .other = 6, .swap = true }, .{ .other = 4, .swap = true }, .{ .other = 4, .swap = false } }) |case| {
        errdefer std.debug.print("category 3 and {d}, swap {}\n", .{ case.other, case.swap });
        const b = entry(fixture, 0x00, case.other, 1);
        const data = try allocator.dupe(u8, fixture);
        defer allocator.free(data);
        if (case.swap) std.mem.swap(u8, &data[three.at], &data[b.at]) else data[three.at] = case.other;
        var report = try jpegz.validate(allocator, data);
        defer report.deinit(allocator);
        try std.testing.expect(!report.isValid());
        const f = (try stopFinding(report.findings.items)) orelse return error.TestExpectedStopFinding;
        errdefer std.debug.print("{s}\n", .{f.detail.?});
        var buf: [256]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, f.detail.?, "edits to 2 different canonical Huffman tables each make the ") != null);
        try std.testing.expect(std.mem.indexOf(u8, f.detail.?, ", and 63 of the scan's 63 intervals that end in an RST: ") != null);
        const dc = if (case.swap)
            try std.fmt.bufPrint(&buf, "in DC 0 (bytes {d} to {d}), swapping bytes {d} and {d} (symbols {d} and {d}, 0x{X:0>2} and 0x03)", .{ three.begin, three.end, three.at, b.at, three.index, b.index, case.other })
        else
            try std.fmt.bufPrint(&buf, "in DC 0 (bytes {d} to {d}), reading byte {d} (symbol {d}) as 0x03 or 0x07 instead of 0x04", .{ three.begin, three.end, three.at, three.index });
        try std.testing.expect(std.mem.indexOf(u8, f.detail.?, dc) != null);
        try std.testing.expect(std.mem.indexOf(u8, f.detail.?, try std.fmt.bufPrint(&buf, "in AC 0 (bytes {d} to {d}), swapping bytes {d} and {d} (symbols {d} and {d}, 0x01 and 0x02)", .{ c.begin, c.end, c.at, d.at, c.index, d.index })) != null);
        try std.testing.expect(std.mem.indexOf(u8, f.detail.?, "; damage to one of those tables hypothesized, which one not determined") != null);
        try std.testing.expect(std.mem.indexOf(u8, f.detail.?, "damage to that table") == null);
        // The control: the AC repair applied gives a valid file.
        std.mem.swap(u8, &data[c.at], &data[d.at]);
        var other = try jpegz.validate(allocator, data);
        defer other.deinit(allocator);
        try std.testing.expect(other.isValid());
    }
}

test "large intervals: the repair search runs before failures that persist stop the scan" {
    // Intervals of 1.3 KiB: by the 16th, when enough have failed to call
    // for the search, the failures also span the 16 KiB after which they
    // stop a scan without a repair. That stop used to win, so the search
    // never ran on images with large intervals; it now runs first. DC 0's
    // category-7 symbol becomes 0.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/huffman_restart_40x144_rgb444_q100_noise.jpg");
    // The premise: the first 16 intervals span at least 16 KiB.
    var rst: [17]usize = undefined;
    var n: usize = 0;
    for (0..fixture.len - 1) |i| if (n < rst.len and fixture[i] == 0xff and fixture[i + 1] >= 0xd0 and fixture[i + 1] <= 0xd7) {
        rst[n] = i;
        n += 1;
    };
    try std.testing.expectEqual(@as(usize, 17), n);
    try std.testing.expect(rst[15] - rst[0] >= 15 * 1024);
    const e = entry(fixture, 0x00, 0x07, 1);
    const data = try dupeWith(allocator, fixture, e.at, 0x00);
    defer allocator.free(data);
    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    var buf: [640]u8 = undefined;
    const want = try std.fmt.bufPrint(&buf, "decoding stopped: 15 of the last 16 restart intervals did not decode correctly, and one edit to canonical Huffman table DC 0 (bytes {d} to {d}) makes the 15 sampled failing intervals decode cleanly and keeps the 1 sampled good interval clean: reading byte {d} (symbol {d}) as 0x07 instead of 0x00; with it, 17 of the scan's 17 intervals that end in an RST decode cleanly; damage to that table hypothesized; faults surfaced while reading AC 0: 4, AC 1: 6", .{ e.begin, e.end, e.at, e.index });
    const f = (try stopFinding(report.findings.items)) orelse return error.TestExpectedStopFinding;
    try std.testing.expectEqualStrings(want, f.detail.?);
}

test "a progressive scan's damaged table is named and its refinements are not judged" {
    // The first luma AC scan (Y 1..5, 64 one-block intervals) reads AC
    // table 0, defined just before it; its EOB symbol becomes 0x0B. Both
    // luma refinements of the band are then not judged.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/huffman_restart_64x64_rgb420_progressive_1b.jpg");
    const e = entry(fixture, 0x10, 0x00, 1);
    const data = try dupeWith(allocator, fixture, e.at, 0x0b);
    defer allocator.free(data);
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    try decodeFindings(allocator, data, &sink);
    var buf: [512]u8 = undefined;
    const want = try std.fmt.bufPrint(&buf, "decoding stopped: 16 of the last 16 restart intervals did not decode correctly, and one edit to canonical Huffman table AC 0 (bytes {d} to {d}) makes the 16 sampled failing intervals decode cleanly: reading byte {d} (symbol {d}) as 0x00 instead of 0x0B; with it, 63 of the scan's 63 intervals that end in an RST decode cleanly; damage to that table hypothesized; faults surfaced while reading AC 0: 16", .{ e.begin, e.end, e.at, e.index });
    const f = (try stopFinding(sink.items())) orelse return error.TestExpectedStopFinding;
    try std.testing.expectEqualStrings(want, f.detail.?);
    var overflows: usize = 0;
    var notes: usize = 0;
    for (sink.items()) |g| {
        overflows += @intFromBool(g.code == .dct_coefficient_overflow);
        notes += @intFromBool(g.code == .scan_not_judged);
    }
    try std.testing.expectEqual(@as(usize, 16), overflows);
    try std.testing.expectEqual(@as(usize, 2), notes);
}

test "a burst over many small intervals does not stop the scan" {
    // 32 consecutive one-block intervals of the first luma AC scan are
    // destroyed (each starts with sixteen 1 bits): far more than 75% of 16
    // in a row, but no table edit explains them and they span far less than
    // 16 KiB, so this is a burst, not a codebook. Every damaged interval
    // gets its fault and decoding resumes after the burst.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/huffman_restart_64x64_rgb420_progressive_1b.jpg");
    const p = h.Parsed.of(fixture);
    const s = p.scans[1];
    var data = try allocator.dupe(u8, fixture);
    defer allocator.free(data);
    var i: usize = 41;
    while (i >= 10) : (i -= 1) {
        const span = h.interval(data, s.entropy, i);
        const next = try h.splice(allocator, data, span, &.{ 0xff, 0x00, 0xff, 0x00 });
        allocator.free(data);
        data = next;
    }
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    try decodeFindings(allocator, data, &sink);
    try std.testing.expect(try stopFinding(sink.items()) == null);
    // Nor is any table named at the scan's end: no edit explains a burst.
    for (sink.items()) |f| try std.testing.expect(std.mem.indexOf(u8, f.detail orelse "", "canonical Huffman table") == null);
    var faults: usize = 0;
    for (sink.items()) |f| faults += @intFromBool(f.severity == .fail and f.code == .entropy_decode_invalid);
    try std.testing.expectEqual(@as(usize, 32), faults);
}

/// No restart-marker findings: the RSTs of these files are all in order.
fn expectNoMarkerFindings(items: []const jpegz.Finding) !void {
    for (items) |f| {
        errdefer std.debug.print("{t}: {s}\n", .{ f.code, f.detail orelse "" });
        try std.testing.expect(f.code != .restart_marker_unexpected and f.code != .restart_marker_missing);
    }
}

test "damage to a lossless table: the repair search names the byte and the true value" {
    // 64x64 RGB, predictor 1, one DC table for all components, a restart
    // every row (64 intervals). A category symbol becomes another legal
    // one; the decoder, out of step, leaves data before most RSTs.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/huffman_restart_64x64_rgb_lossless_p1_rst1.jpg");
    for ([_][2]u8{ .{ 0x08, 0x09 }, .{ 0x03, 0x02 } }) |c| {
        errdefer std.debug.print("symbol 0x{X:0>2} as 0x{X:0>2}\n", .{ c[0], c[1] });
        const e = entry(fixture, 0x00, c[0], 1);
        const data = try dupeWith(allocator, fixture, e.at, c[1]);
        defer allocator.free(data);
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        try decodeFindings(allocator, data, &sink);
        const f = (try stopFinding(sink.items())) orelse return error.TestExpectedStopFinding;
        const d = f.detail.?;
        var buf: [256]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, d, try std.fmt.bufPrint(&buf, "one edit to canonical Huffman table DC 0 (bytes {d} to {d})", .{ e.begin, e.end })) != null);
        try std.testing.expect(std.mem.indexOf(u8, d, try std.fmt.bufPrint(&buf, ": reading byte {d} (symbol {d}) as 0x{X:0>2} instead of 0x{X:0>2};", .{ e.at, e.index, c[0], c[1] })) != null);
        try std.testing.expectEqual(@as(?u64, e.at), f.offset);
        try expectNoMarkerFindings(sink.items());
        // SOF3 validation walks past faults too, and reaches the same finding.
        var report = try jpegz.validate(allocator, data);
        defer report.deinit(allocator);
        const v = (try stopFinding(report.findings.items)) orelse return error.TestExpectedStopFinding;
        try std.testing.expectEqual(@as(?u64, e.at), v.offset);
        try std.testing.expectEqualStrings(d, v.detail.?);
        try expectNoMarkerFindings(report.findings.items);
    }
}

test "a lossless restart marker that is really missing: decoding goes on from the data after it" {
    // RST k is cut out, so interval k+1's data follows interval k's. The
    // next marker is then not the RST expected, so the decoder keeps reading
    // where it is, and every sample matches the clean file's.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/huffman_restart_64x64_rgb_lossless_p1_rst1.jpg");
    const p = h.Parsed.of(fixture);
    const span = h.interval(fixture, p.scans[0].entropy, 10);
    try std.testing.expect(fixture[span[1]] == 0xff and fixture[span[1] + 1] >= 0xd0 and fixture[span[1] + 1] <= 0xd7);
    const data = try std.mem.concat(allocator, u8, &.{ fixture[0..span[1]], fixture[span[1] + 2 ..] });
    defer allocator.free(data);
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var got = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
    defer got.deinit(allocator);
    var clean = try jpegz.decode(allocator, fixture);
    defer clean.deinit(allocator);
    try std.testing.expectEqualSlices(u8, clean.pixels, got.pixels);
    var missing: usize = 0;
    for (sink.items()) |f| {
        missing += @intFromBool(f.code == .restart_marker_missing);
        try std.testing.expect(f.code != .restart_marker_unexpected);
    }
    try std.testing.expectEqual(@as(usize, 1), missing);
}

test "data a damaged table leaves before an RST does not shift the restart count" {
    // A symbol becomes a shorter category, so intervals end with data left
    // before their RST, behind pad bits that are mixed, all 1 or all 0. The
    // decoder must move to each expected RST instead of decoding the next
    // interval from those bits, which made it report RSTs the file has in
    // order as missing or out of sequence (restart_resync.zig).
    const allocator = std.testing.allocator;
    const Case = struct { data: []const u8, tcth: u8, from: u8, to: u8, zero_padded: bool };
    for ([_]Case{
        .{ .data = @embedFile("fixtures/baseline_128x128_dri4.jpg"), .tcth = 0x00, .from = 0x03, .to = 0x02, .zero_padded = false },
        .{ .data = @embedFile("fixtures/huffman_restart_64x64_rgb420_progressive_1b.jpg"), .tcth = 0x10, .from = 0x21, .to = 0x12, .zero_padded = true },
        .{ .data = @embedFile("fixtures/huffman_restart_64x64_rgb420_progressive_1b.jpg"), .tcth = 0x10, .from = 0x11, .to = 0x01, .zero_padded = false },
    }, 0..) |c, ci| {
        errdefer std.debug.print("case {d}\n", .{ci});
        const e = entry(c.data, c.tcth, c.from, 1);
        const data = try dupeWith(allocator, c.data, e.at, c.to);
        defer allocator.free(data);
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        try decodeFindings(allocator, data, &sink);
        try expectNoMarkerFindings(sink.items());
        // Whole bytes after zero padding are FAIL 8 at the first, and they
        // run exactly to an RST.
        var after_zero: usize = 0;
        for (sink.items()) |f| if (f.code == .extraneous_bytes_before_marker and std.mem.indexOf(u8, f.detail.?, "after zero padding") != null) {
            after_zero += 1;
            const n = try std.fmt.parseInt(usize, f.detail.?[0..std.mem.indexOfScalar(u8, f.detail.?, ' ').?], 10);
            const at: usize = @intCast(f.offset.?);
            try std.testing.expect(f.offset_is_exact);
            try std.testing.expect(data[at + n] == 0xff and data[at + n + 1] >= 0xd0 and data[at + n + 1] <= 0xd7);
        };
        try std.testing.expectEqual(c.zero_padded, after_zero > 0);
    }
}
