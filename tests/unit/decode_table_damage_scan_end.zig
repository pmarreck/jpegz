//! Sparse damage to a Huffman table, named at the scan's end (validate,
//! 2026-11-29). A damaged code that few blocks use fails too few restart
//! intervals to stop the scan, so the scan decodes to its end with a fault
//! for each failing interval. When at least five intervals failed, the
//! repair search runs over the whole scan. When one edit makes every
//! failing interval decode cleanly and keeps every other one clean, one
//! finding names the table and the edit. With fewer failures, an edit that
//! happens to parse damaged entropy data cleanly is too likely, so nothing
//! is named. Nor is an edit that nearly every clean interval reads,
//! against few failing ones (more than 8 to 1): such an edit can fit by
//! chance even at six failures. With both rules, three runs of 21,600
//! entropy-only cases each drew no false name
//! (docs/measurements/huffman-table-damage-2026-11-29.md).

const std = @import("std");
const jpegz = @import("jpegz");

/// Gray, a restart every block: 64 one-block intervals.
const gray = @embedFile("fixtures/huffman_restart_64x64_gray_1b.jpg");
const progressive = @embedFile("fixtures/huffman_restart_64x64_rgb420_progressive_1b.jpg");
/// Gray, a restart every four blocks: 63 intervals end in an RST.
const dri4 = @embedFile("fixtures/baseline_128x128_dri4.jpg");

/// `data` with bytes `a` and `b` swapped, after checking their values.
fn swapped(allocator: std.mem.Allocator, data: []const u8, a: usize, va: u8, b: usize, vb: u8) ![]u8 {
    try std.testing.expectEqual(va, data[a]);
    try std.testing.expectEqual(vb, data[b]);
    const out = try allocator.dupe(u8, data);
    out[a] = vb;
    out[b] = va;
    return out;
}

/// The findings of a tolerant decode of `data`, which strict decoding
/// rejects.
fn findings(allocator: std.mem.Allocator, data: []const u8) !jpegz.FindingsSink {
    if (jpegz.decode(allocator, data)) |img| {
        var i = img;
        i.deinit(allocator);
        return error.TestExpectedStrictFailure;
    } else |_| {}
    var sink = jpegz.FindingsSink.init(allocator);
    errdefer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
    image.deinit(allocator);
    return sink;
}

/// The scan-end table finding in `items`, or null. There is at most one,
/// it is FAIL, and its offset is a hypothesis, not exact. No stop fired.
fn scanEndFinding(items: []const jpegz.Finding) !?jpegz.Finding {
    var found: ?jpegz.Finding = null;
    for (items) |f| {
        const detail = f.detail orelse "";
        try std.testing.expect(!std.mem.startsWith(u8, detail, "decoding stopped"));
        if (f.code != .huffman_table_corrupt or std.mem.indexOf(u8, detail, "restart intervals that end in an RST did not decode correctly") == null) continue;
        try std.testing.expect(found == null);
        try std.testing.expectEqual(jpegz.Severity.fail, f.severity);
        try std.testing.expect(!f.offset_is_exact);
        found = f;
    }
    return found;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("missing \"{s}\" in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedSubstring;
    }
}

test "sparse damage to a DC table is named at the scan's end" {
    // Swapping DC 0's symbols 4 and 5 (bytes 127 and 128) fails the 8
    // intervals whose DC difference has category 4 or 5: too few to stop
    // the scan, enough to name the table at its end.
    const allocator = std.testing.allocator;
    const data = try swapped(allocator, gray, 127, 0x04, 128, 0x05);
    defer allocator.free(data);
    var sink = try findings(allocator, data);
    defer sink.deinit();
    const f = (try scanEndFinding(sink.items())) orelse return error.TestExpectedScanEndFinding;
    const detail = f.detail.?;
    try std.testing.expect(std.mem.startsWith(u8, detail, "8 of the scan's 63 restart intervals that end in an RST did not decode correctly, and one edit to canonical Huffman table DC 0 (bytes 106 to 134)"));
    try expectContains(detail, "swapping bytes 127 and 128");
    try expectContains(detail, "with it, 63 of the scan's 63 intervals that end in an RST decode cleanly");
    try std.testing.expectEqual(@as(?u64, 127), f.offset);
}

test "with fewer than five failed intervals no table is named" {
    // Swapping DC 0's bytes 125 and 130 (symbols 2 and 7) fails 4
    // intervals: below the floor, a chance fit is too likely to name
    // anything, so nothing is named.
    const allocator = std.testing.allocator;
    const data = try swapped(allocator, gray, 125, 0x02, 130, 0x07);
    defer allocator.free(data);
    var sink = try findings(allocator, data);
    defer sink.deinit();
    try std.testing.expect(try scanEndFinding(sink.items()) == null);
    // One FAIL at each failing interval's boundary (pad bits or entropy).
    var fails: usize = 0;
    for (sink.items()) |f| fails += @intFromBool(f.severity == .fail);
    try std.testing.expectEqual(@as(usize, 4), fails);
}

test "at five failed intervals the table is named, when few clean intervals read the edit" {
    // Swapping AC 0's bytes 172 and 173 fails 5 intervals. Under the file's
    // tables, the edit's entry is read by few clean intervals against the 5
    // failing ones, so AC 0 and byte 173 are named, the true value 0x71
    // among those that fit.
    const allocator = std.testing.allocator;
    const data = try swapped(allocator, gray, 172, 0x22, 173, 0x71);
    defer allocator.free(data);
    var sink = try findings(allocator, data);
    defer sink.deinit();
    const f = (try scanEndFinding(sink.items())) orelse return error.TestExpectedScanEndFinding;
    try std.testing.expectEqual(@as(?u64, 173), f.offset);
    try expectContains(f.detail.?, "5 of the scan's 63 restart intervals that end in an RST did not decode correctly");
    try expectContains(f.detail.?, "one edit to canonical Huffman table AC 0");
    try expectContains(f.detail.?, "reading byte 173 (symbol 17) as");
    try expectContains(f.detail.?, "0x71");
    // Each failing interval runs out of data under the swapped codes: one
    // premature end each (a WARN from the decoder; validation reports FAIL).
    var ends: usize = 0;
    for (sink.items()) |item| ends += @intFromBool(item.code == .insufficient_data);
    try std.testing.expectEqual(@as(usize, 5), ends);
}

test "an edit that leaves other intervals failing is not named" {
    // Entropy-only damage, tables intact: one byte changed in each of six
    // intervals (a false-attribution control case). The best table edit
    // makes the six failing intervals decode cleanly but leaves only 35 of
    // the scan's 63 clean, so it does not hold over the whole scan and is
    // not named.
    const allocator = std.testing.allocator;
    const edits = [_][3]u16{
        .{ 898, 0x8A, 0xDC },  .{ 1127, 0x44, 0x48 }, .{ 1480, 0xE3, 0x46 },
        .{ 1578, 0xD2, 0xAA }, .{ 1812, 0x91, 0x67 }, .{ 2023, 0x27, 0x4F },
    };
    const data = try allocator.dupe(u8, dri4);
    defer allocator.free(data);
    for (edits) |e| {
        try std.testing.expectEqual(@as(u8, @intCast(e[1])), data[e[0]]);
        data[e[0]] = @intCast(e[2]);
    }
    var sink = try findings(allocator, data);
    defer sink.deinit();
    try std.testing.expect(try scanEndFinding(sink.items()) == null);
}

test "an edit that nearly every clean interval reads is not named, even past the floor" {
    // Entropy-only damage, tables intact (held-out false-attribution case:
    // seed 20261130, one byte in each of eight intervals, round 123). Six
    // intervals fail. Swapping AC 0's symbols 0x01 and 0x02 makes them and
    // every other interval decode cleanly, yet 57 clean intervals read
    // those entries against 6 failing ones (9.5 to 1): a chance fit, not
    // named.
    const allocator = std.testing.allocator;
    const edits = [_][3]u16{
        .{ 1353, 0x51, 0x5C }, .{ 1388, 0x58, 0x98 }, .{ 1453, 0xDA, 0x6B }, .{ 1746, 0x52, 0xC5 },
        .{ 1781, 0xE8, 0x45 }, .{ 2080, 0x47, 0x3A }, .{ 2191, 0x22, 0xEC }, .{ 2229, 0xC0, 0x65 },
    };
    const data = try allocator.dupe(u8, dri4);
    defer allocator.free(data);
    for (edits) |e| {
        try std.testing.expectEqual(@as(u8, @intCast(e[1])), data[e[0]]);
        data[e[0]] = @intCast(e[2]);
    }
    var sink = try findings(allocator, data);
    defer sink.deinit();
    try std.testing.expect(try scanEndFinding(sink.items()) == null);
}

test "a progressive DC scan's sparse table damage is named at its end" {
    // The interleaved DC scan has 16 one-MCU intervals. Swapping DC 1's
    // symbols 0 and 1 (bytes 224 and 225) fails the 7 whose chroma DC
    // differences use them.
    const allocator = std.testing.allocator;
    const data = try swapped(allocator, progressive, 224, 0x04, 225, 0x02);
    defer allocator.free(data);
    var sink = try findings(allocator, data);
    defer sink.deinit();
    const f = (try scanEndFinding(sink.items())) orelse return error.TestExpectedScanEndFinding;
    const detail = f.detail.?;
    try std.testing.expect(std.mem.startsWith(u8, detail, "7 of the scan's 15 restart intervals that end in an RST did not decode correctly, and one edit to canonical Huffman table DC 1 (bytes 207 to 230)"));
    try expectContains(detail, "swapping bytes 224 and 225");
    try expectContains(detail, "with it, 15 of the scan's 15 intervals that end in an RST decode cleanly");
}
