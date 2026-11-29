//! Restart markers and faults inside a scan, judged by validation (owner,
//! 2026-11-28: "If it is possible to record an error and try to parse past
//! it, I think we should"). The SOF3 validator now walks past faults as the
//! decoders do (lossless_walk.zig), and every walker resynchronizes a wrong
//! RST without shifting its count (restart_resync.zig).

const std = @import("std");
const jpegz = @import("jpegz");
const h = @import("tolerant_helpers.zig");

/// The offset of the `nth` (1-based) RST marker in `data`.
fn rstAt(data: []const u8, nth: usize) usize {
    var seen: usize = 0;
    for (0..data.len - 1) |i| if (data[i] == 0xff and data[i + 1] >= 0xd0 and data[i + 1] <= 0xd7) {
        seen += 1;
        if (seen == nth) return i;
    };
    unreachable;
}

fn fails(items: []const jpegz.Finding) usize {
    var n: usize = 0;
    for (items) |f| n += @intFromBool(f.severity == .fail);
    return n;
}

test "one damaged RST number costs only its finding, in every format" {
    // The third RST's number is changed by each distance libjpeg's resync
    // distinguishes: one or two ahead, too far, one or two behind. The
    // marker after it continues the count from the RST expected, so it was
    // damaged in place: validation reports it once (57, exact), no interval
    // is lost, and a tolerant decode gives the clean file's picture.
    const allocator = std.testing.allocator;
    const files = [_][]const u8{
        @embedFile("fixtures/baseline_128x128_dri4.jpg"),
        @embedFile("fixtures/huffman_restart_64x64_rgb420_progressive_1b.jpg"),
        @embedFile("fixtures/huffman_restart_64x64_rgb_lossless_p1_rst1.jpg"),
    };
    for (files, 0..) |fixture, fi| {
        var clean = try jpegz.decode(allocator, fixture);
        defer clean.deinit(allocator);
        for ([_]u8{ 1, 2, 4, 6, 7 }) |delta| {
            errdefer std.debug.print("file {d}, delta {d}\n", .{ fi, delta });
            const at = rstAt(fixture, 3);
            const data = try allocator.dupe(u8, fixture);
            defer allocator.free(data);
            data[at + 1] = 0xd0 + ((data[at + 1] - 0xd0 + delta) & 7);
            var report = try jpegz.validate(allocator, data);
            defer report.deinit(allocator);
            errdefer for (report.findings.items) |f| std.debug.print("  {t} {?d} {s}\n", .{ f.code, f.offset, f.detail orelse "" });
            try std.testing.expectEqual(@as(usize, 1), fails(report.findings.items));
            for (report.findings.items) |f| if (f.severity == .fail) {
                try std.testing.expectEqual(jpegz.FindingCode.restart_marker_unexpected, f.code);
                try std.testing.expectEqual(@as(?u64, at), f.offset);
                try std.testing.expect(f.offset_is_exact);
            };
            var got = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true });
            defer got.deinit(allocator);
            try std.testing.expectEqualSlices(u8, clean.pixels, got.pixels);
        }
    }
}

test "SOF3 validation records each damaged interval and goes on" {
    // Intervals 5 and 40 of 64 start with sixteen 1 bits, which no code can
    // begin: one 74 at each, exact, and nothing else. The walk used to stop
    // at the first.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/huffman_restart_64x64_rgb_lossless_p1_rst1.jpg");
    var data = try allocator.dupe(u8, fixture);
    defer allocator.free(data);
    var starts: [2]usize = undefined;
    for ([_]usize{ 5, 40 }, 0..) |i, k| {
        const span = h.interval(data, h.Parsed.of(data).scans[0].entropy, i);
        starts[k] = span[0];
        const next = try h.splice(allocator, data, span, &.{ 0xff, 0x00, 0xff, 0x00 });
        allocator.free(data);
        data = next;
    }
    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    errdefer for (report.findings.items) |f| std.debug.print("  {t} {?d} {s}\n", .{ f.code, f.offset, f.detail orelse "" });
    try std.testing.expect(!report.isValid());
    try std.testing.expectEqual(@as(usize, 2), fails(report.findings.items));
    var k: usize = 0;
    for (report.findings.items) |f| if (f.severity == .fail) {
        try std.testing.expectEqual(jpegz.FindingCode.entropy_decode_invalid, f.code);
        try std.testing.expectEqual(@as(?u64, starts[k]), f.offset);
        try std.testing.expect(f.offset_is_exact);
        k += 1;
    };
}

/// A copy of `data` whose frame claims `height` lines.
fn withHeight(allocator: std.mem.Allocator, data: []const u8, height: u16) ![]u8 {
    const out = try allocator.dupe(u8, data);
    var pos: usize = 2;
    while (pos + 4 <= out.len) {
        const m = out[pos + 1];
        if (m == 0xc0 or m == 0xc1 or m == 0xc2 or m == 0xc3 or m == 0xc9 or m == 0xca) {
            std.mem.writeInt(u16, out[pos + 5 ..][0..2], height, .big);
            return out;
        }
        pos += 2 + ((@as(usize, out[pos + 2]) << 8) | out[pos + 3]);
    }
    unreachable;
}

fn stops(items: []const jpegz.Finding) usize {
    var n: usize = 0;
    for (items) |f| n += @intFromBool(std.mem.startsWith(u8, f.detail orelse "", "decoding stopped"));
    return n;
}

test "a scan whose data ends early is not taken for a damaged table" {
    // The frame claims many more lines than the data holds, so thousands of
    // restart intervals follow the data's end. They are not data: no
    // interval after the end is judged, and no table damage is hypothesized
    // (each used to count the same bytes again, until a persistence stop
    // named the Huffman table).
    const allocator = std.testing.allocator;
    {
        // SOF3 validation: EOI where an RST belongs is a truncation, as on
        // the sequential path, and nothing else.
        const data = try withHeight(allocator, @embedFile("fixtures/huffman_restart_64x64_rgb_lossless_p1_rst1.jpg"), 8192);
        defer allocator.free(data);
        var report = try jpegz.validate(allocator, data);
        defer report.deinit(allocator);
        errdefer for (report.findings.items) |f| std.debug.print("  {t} {?d} {s}\n", .{ f.code, f.offset, f.detail orelse "" });
        try std.testing.expectEqual(@as(usize, 0), stops(report.findings.items));
        try std.testing.expectEqual(@as(usize, 1), fails(report.findings.items));
        for (report.findings.items) |f| if (f.severity == .fail) {
            try std.testing.expectEqual(jpegz.FindingCode.truncated_stream, f.code);
            try std.testing.expectEqualStrings("EOI where a restart marker and further restart intervals belong", f.detail.?);
        };
    }
    {
        // Sequential: the last interval with data is damaged at its start,
        // so the decoder abandons it at EOI and passes the 4,032 intervals
        // the frame claims after it, each ending where its data did.
        const tall = try withHeight(allocator, @embedFile("fixtures/baseline_128x128_dri4.jpg"), 8192);
        defer allocator.free(tall);
        const span = h.interval(tall, h.Parsed.of(tall).scans[0].entropy, 63);
        try std.testing.expect(span[1] - span[0] > 20);
        const data = try h.splice(allocator, tall, .{ span[0], span[0] + 2 }, &.{ 0xff, 0x00, 0xff, 0x00 });
        defer allocator.free(data);
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
        defer image.deinit(allocator);
        errdefer for (sink.items()) |f| std.debug.print("  {t} {?d} {s}\n", .{ f.code, f.offset, f.detail orelse "" });
        try std.testing.expectEqual(@as(usize, 0), stops(sink.items()));
    }
}

test "an RST in a scan without a restart interval is named as such" {
    // DRI 0: an RST before EOI cuts the data short (a premature end), and
    // the RST itself is 57 with a text that does not place it after the
    // final MCU.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/lossless_16x16_gray_dri.jpg");
    // Drop the DRI segment, so the RSTs stand in a scan without restarts.
    var pos: usize = 2;
    while (!(fixture[pos] == 0xff and fixture[pos + 1] == 0xdd)) pos += 2 + ((@as(usize, fixture[pos + 2]) << 8) | fixture[pos + 3]);
    const data = try std.mem.concat(allocator, u8, &.{ fixture[0..pos], fixture[pos + 6 ..] });
    defer allocator.free(data);
    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    errdefer for (report.findings.items) |f| std.debug.print("  {t} {?d} {s}\n", .{ f.code, f.offset, f.detail orelse "" });
    var named: usize = 0;
    for (report.findings.items) |f| if (f.code == .restart_marker_unexpected) {
        named += 1;
        try std.testing.expectEqualStrings("restart marker in a scan without a restart interval (DRI 0)", f.detail.?);
    };
    try std.testing.expectEqual(@as(usize, 1), named);
}

test "a cut-out RST is one 56 where it belongs, and every interval still decodes" {
    // The interval before it ends with valid padding, then the next
    // interval's bytes run to the RST after the missing one. Those bytes are
    // data, not extraneous: 56 exact where the RST belongs, and they are read
    // as the next interval, so a tolerant decode gives the clean picture.
    // (They used to be skipped as FAIL 8, losing the interval, with a 57 for
    // the in-order RST after them.)
    const allocator = std.testing.allocator;
    const files = [_][]const u8{
        @embedFile("fixtures/baseline_128x128_dri4.jpg"),
        @embedFile("fixtures/huffman_restart_64x64_rgb420_progressive_1b.jpg"),
        @embedFile("fixtures/huffman_restart_64x64_rgb_lossless_p1_rst1.jpg"),
    };
    for (files, 0..) |fixture, fi| {
        errdefer std.debug.print("file {d}\n", .{fi});
        const at = rstAt(fixture, 5);
        const data = try std.mem.concat(allocator, u8, &.{ fixture[0..at], fixture[at + 2 ..] });
        defer allocator.free(data);
        var report = try jpegz.validate(allocator, data);
        defer report.deinit(allocator);
        errdefer for (report.findings.items) |f| std.debug.print("  {t} {?d} {s}\n", .{ f.code, f.offset, f.detail orelse "" });
        try std.testing.expectEqual(@as(usize, 1), fails(report.findings.items));
        for (report.findings.items) |f| if (f.severity == .fail) {
            try std.testing.expectEqual(jpegz.FindingCode.restart_marker_missing, f.code);
            try std.testing.expectEqual(@as(?u64, at), f.offset);
            try std.testing.expect(f.offset_is_exact);
        };
        var clean = try jpegz.decode(allocator, fixture);
        defer clean.deinit(allocator);
        var got = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true });
        defer got.deinit(allocator);
        try std.testing.expectEqualSlices(u8, clean.pixels, got.pixels);
    }
}

test "a frame that claims more lines than its data holds keeps its picture" {
    // The frame claims 512 lines; the data codes the first 64 or 128, then
    // EOI (or the next scan's DHT) stands where an RST belongs. A tolerant
    // decode records that once per scan, abandons the intervals after it
    // and gives the picture; the decoders used to fail the whole decode.
    // Sequential and lossless rows above the end match the clean file's.
    const allocator = std.testing.allocator;
    const Case = struct { data: []const u8, rows: usize, exact_rows: bool };
    for ([_]Case{
        .{ .data = @embedFile("fixtures/baseline_128x128_dri4.jpg"), .rows = 128, .exact_rows = true },
        .{ .data = @embedFile("fixtures/huffman_restart_64x64_rgb_lossless_p1_rst1.jpg"), .rows = 64, .exact_rows = true },
        // Progressive: a band abandoned anywhere leaves later refinements
        // not judged, so only the picture's existence is checked.
        .{ .data = @embedFile("fixtures/huffman_restart_64x64_rgb420_progressive_1b.jpg"), .rows = 64, .exact_rows = false },
        // Arithmetic (SOF9, SOF10): the same, through finishSegment.
        .{ .data = @embedFile("fixtures/arith_restart_32x32_gray_1b.jpg"), .rows = 32, .exact_rows = true },
        .{ .data = @embedFile("fixtures/arith_restart_32x32_rgb420_progressive_1b.jpg"), .rows = 32, .exact_rows = false },
    }, 0..) |c, ci| {
        errdefer std.debug.print("case {d}\n", .{ci});
        const data = try withHeight(allocator, c.data, 512);
        defer allocator.free(data);
        if (jpegz.decode(allocator, data)) |img| {
            var i = img;
            i.deinit(allocator);
            return error.TestExpectedStrictFailure;
        } else |_| {}
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var got = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
        defer got.deinit(allocator);
        errdefer for (sink.items()) |f| std.debug.print("  {t} {?d} {s}\n", .{ f.code, f.offset, f.detail orelse "" });
        try std.testing.expectEqual(@as(u32, 512), got.height);
        try std.testing.expectEqual(@as(usize, 0), stops(sink.items()));
        var ended: usize = 0;
        for (sink.items()) |f| ended += @intFromBool(f.code == .truncated_stream or f.code == .restart_marker_missing);
        try std.testing.expect(ended >= 1);
        if (!c.exact_rows) continue;
        var clean = try jpegz.decode(allocator, c.data);
        defer clean.deinit(allocator);
        try std.testing.expectEqualSlices(u8, clean.pixels, got.pixels[0..clean.pixels.len]);
    }
}
