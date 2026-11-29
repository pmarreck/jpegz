//! Tolerant lossless (SOF3) decoding past damage inside a scan (owner,
//! 2026-11-28). With `lenient = true`, a difference that cannot be decoded
//! records the finding the SOF3 validator gives it and abandons only the
//! rest of that restart interval, whose samples reconstruct with zero
//! differences; decoding resumes at the next restart marker. A strict decode
//! still fails.
//!
//! Oracle: the damaged interval starts with sixteen 1 bits, which no
//! Huffman code can begin, so the fault lies at its first code. The decode
//! must then equal libjpeg-turbo's decode of the same file whose interval
//! codes every difference as 0: after a restart every sample of it is the
//! initial prediction.

const std = @import("std");
const jpegz = @import("jpegz");
const h = @import("tolerant_helpers.zig");

fn strictFails(allocator: std.mem.Allocator, data: []const u8) !void {
    if (jpegz.decode(allocator, data)) |img| {
        var i = img;
        i.deinit(allocator);
        return error.TestExpectedStrictFailure;
    } else |_| {}
}

/// The one FAIL in `items`: 74 at `offset`, exact.
fn expectOneFault(items: []const jpegz.Finding, offset: usize) !void {
    var fails: usize = 0;
    for (items) |f| if (f.severity == .fail) {
        fails += 1;
        try std.testing.expectEqual(jpegz.FindingCode.entropy_decode_invalid, f.code);
        try std.testing.expectEqual(@as(?u64, offset), f.offset);
        try std.testing.expect(f.offset_is_exact);
    };
    try std.testing.expectEqual(@as(usize, 1), fails);
}

test "a tolerant lossless decode abandons a damaged restart interval and resumes at the next" {
    const allocator = std.testing.allocator;
    // 16x16, three components, predictor 7, Pt 2, a restart every row.
    const fixture = @embedFile("fixtures/lossless_16x16_rgb_p8_pt2_sel7_rst1.jpg");
    const p = h.Parsed.of(fixture);
    const s = p.scans[0];
    const mcus = p.width * p.height;
    for ([_]usize{ 0, 7, 15 }) |i| {
        errdefer std.debug.print("interval {d}\n", .{i});
        const span = h.interval(fixture, s.entropy, i);
        var bits: h.Bits = .{};
        defer bits.out.deinit(allocator);
        for (0..@min(p.restart, mcus - i * p.restart)) |_| for (0..s.comps.len / 2) |j| try bits.put(allocator, s.zero_dc[j].?);
        const zero = try bits.finish(allocator);
        defer allocator.free(zero);
        const expected = try h.splice(allocator, fixture, span, zero);
        defer allocator.free(expected);
        const damaged = try h.splice(allocator, fixture, span, &.{ 0xff, 0x00, 0xff, 0x00 });
        defer allocator.free(damaged);

        try strictFails(allocator, damaged);
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var got = try jpegz.decodeWithOptions(allocator, damaged, .{ .lenient = true, .findings_sink = &sink });
        defer got.deinit(allocator);
        var oracle = try jpegz.internal.wrapperDecode(allocator, expected);
        defer oracle.deinit(allocator);
        try std.testing.expectEqualSlices(u8, oracle.pixels, got.pixels);
        try expectOneFault(sink.items(), span[0]);
    }
}

test "tolerant lossless decoding keeps going in other layouts and precisions" {
    // These files code no zero difference, so no expected file can be built;
    // the decode must still give a picture and one FAIL at the fault.
    const allocator = std.testing.allocator;
    const Case = struct { data: []const u8, interval: usize };
    for ([_]Case{
        .{ .data = @embedFile("fixtures/lossless_16x16_gray_dri.jpg"), .interval = 1 },
        .{ .data = @embedFile("fixtures/lossless_9x7_2comp_p16_pred6_dri9.jpg"), .interval = 3 },
    }, 0..) |c, ci| {
        errdefer std.debug.print("case {d}\n", .{ci});
        const p = h.Parsed.of(c.data);
        const span = h.interval(c.data, p.scans[0].entropy, c.interval);
        const damaged = try h.splice(allocator, c.data, span, &.{ 0xff, 0x00, 0xff, 0x00 });
        defer allocator.free(damaged);
        try strictFails(allocator, damaged);
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var got = try jpegz.decodeWithOptions(allocator, damaged, .{ .lenient = true, .findings_sink = &sink });
        defer got.deinit(allocator);
        try std.testing.expectEqual(p.width * p.height * p.nf * @as(usize, if (p.precision > 8) 2 else 1), got.pixels.len);
        try expectOneFault(sink.items(), span[0]);
    }
}

test "a tolerant lossless decode moves past bytes after the scan's last sample" {
    // FAIL 8 at the first byte; every sample decoded before them, so the
    // picture is the clean file's.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/lossless_16x16_rgb_p8_pt2_sel7_rst1.jpg");
    const p = h.Parsed.of(fixture);
    const s = p.scans[0];
    var last: usize = 0;
    while (true) : (last += 1) {
        const span = h.interval(fixture, s.entropy, last);
        if (fixture[span[1] + 1] < 0xd0 or fixture[span[1] + 1] > 0xd7) break;
    }
    const end = h.interval(fixture, s.entropy, last)[1];
    const damaged = try std.mem.concat(allocator, u8, &.{ fixture[0..end], &.{ 0x12, 0x34 }, fixture[end..] });
    defer allocator.free(damaged);
    try strictFails(allocator, damaged);
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var got = try jpegz.decodeWithOptions(allocator, damaged, .{ .lenient = true, .findings_sink = &sink });
    defer got.deinit(allocator);
    var clean = try jpegz.internal.wrapperDecode(allocator, fixture);
    defer clean.deinit(allocator);
    try std.testing.expectEqualSlices(u8, clean.pixels, got.pixels);
    var fails: usize = 0;
    for (sink.items()) |f| if (f.severity == .fail) {
        fails += 1;
        try std.testing.expectEqual(jpegz.FindingCode.extraneous_bytes_before_marker, f.code);
        try std.testing.expectEqual(@as(?u64, end), f.offset);
    };
    try std.testing.expectEqual(@as(usize, 1), fails);
}

test "a tolerant lossless decode parses past a nonzero AC selector (Ta)" {
    // T.81 Table B.3 gives Ta = 0 for lossless, and no lossless scan reads
    // it; libjpeg-turbo decodes past any value (mutants t3269, t4012 and
    // t4254 set 11, 10 and 1). Strict decoding rejects it; tolerant decoding
    // gives the same pixels as the original.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/lossless_4x4_gradient_pred1.jpg");
    const sos = std.mem.indexOf(u8, fixture, &.{ 0xff, 0xda }).?;
    const selector = sos + 6; // FF DA, length, Ns, Cs, then Td/Ta
    try std.testing.expectEqual(@as(u8, 0x00), fixture[selector] & 0x0f);
    var clean = try jpegz.decode(allocator, fixture);
    defer clean.deinit(allocator);
    for ([_]u8{ 0x01, 0x0a, 0x0b, 0x0f }) |ta| {
        const data = try allocator.dupe(u8, fixture);
        defer allocator.free(data);
        data[selector] = (fixture[selector] & 0xf0) | ta;
        try strictFails(allocator, data);
        var got = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true });
        defer got.deinit(allocator);
        try std.testing.expectEqualSlices(u8, clean.pixels, got.pixels);
    }
    // A Td past 3 names no table: still rejected.
    const data = try allocator.dupe(u8, fixture);
    defer allocator.free(data);
    data[selector] = 0x40;
    try std.testing.expectError(error.InvalidMarker, jpegz.decodeWithOptions(allocator, data, .{ .lenient = true }));
}
