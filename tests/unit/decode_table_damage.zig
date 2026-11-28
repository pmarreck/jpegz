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
    const want = try std.fmt.bufPrint(&buf, "decoding stopped: 16 of the last 16 restart intervals did not decode correctly, and one edit to canonical Huffman table AC 0 (bytes {d} to {d}) makes the 16 sampled failing intervals decode cleanly, keeping 0 sampled good ones clean: reading byte {d} (symbol {d}) as 0x00 instead of 0x0B; damage to that table hypothesized; faults surfaced while reading AC 0: 16", .{ e.begin, e.end, e.at, e.index });
    const f = (try stopFinding(sink.items())) orelse return error.TestExpectedStopFinding;
    try std.testing.expectEqual(@as(?u64, e.at), f.offset);
    try std.testing.expectEqualStrings(want, f.detail.?);
}

test "damage to a DC table is told apart from the AC table where its faults surface" {
    // The luma DC table's category-3 symbol becomes 4: each such
    // difference reads a bit too many, and the decoder, out of step, mostly
    // faults later on AC codes. The search still names DC 0 and the byte,
    // with every value that fits (the true one, 0x03, among them), in the
    // tolerant decode and in validation alike.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/baseline_128x128_dri4.jpg");
    const e = entry(fixture, 0x00, 0x03, 1);
    const data = try dupeWith(allocator, fixture, e.at, 0x04);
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
        const values = d[at..std.mem.indexOfPos(u8, d, at, " instead of 0x04;").?];
        try std.testing.expect(std.mem.indexOf(u8, values, "0x03") != null);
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
    const want = try std.fmt.bufPrint(&buf, "decoding stopped: 16 of the last 16 restart intervals did not decode correctly, and one edit to canonical Huffman table AC 0 (bytes {d} to {d}) makes the 16 sampled failing intervals decode cleanly, keeping 0 sampled good ones clean: reading byte {d} (symbol {d}) as 0x00 instead of 0x0B; damage to that table hypothesized; faults surfaced while reading AC 0: 16", .{ e.begin, e.end, e.at, e.index });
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
    var faults: usize = 0;
    for (sink.items()) |f| faults += @intFromBool(f.severity == .fail and f.code == .entropy_decode_invalid);
    try std.testing.expectEqual(@as(usize, 32), faults);
}
