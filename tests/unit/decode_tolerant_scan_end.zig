//! Tolerant decoding past Huffman faults the decoders used to stop on (owner,
//! 2026-11-28: keep going). Each fault is recorded, then the picture is
//! kept instead of no picture:
//! - sequential: the data ends after the scan's last MCU with no marker
//!   (here the EOI's 0xFF byte is damaged);
//! - progressive: an EOB run continues past the scan's last block (the scan
//!   is abandoned, so refinements of its band are not judged);
//! - progressive: the data ends after a scan with no marker;
//! - sequential: an AC symbol T.81 leaves undefined (size 0, run 1..14),
//!   reported where its code is decoded, then the interval is abandoned.
//! Strict decoding still fails. The end of the data is not a byte of the
//! input, so truncation there is reported at data.len, not exact.

const std = @import("std");
const jpegz = @import("jpegz");

const sequential = @embedFile("fixtures/baseline_16x16_rgb_420.jpg");

fn countFails(items: []const jpegz.Finding, code: jpegz.FindingCode) usize {
    var n: usize = 0;
    for (items) |f| n += @intFromBool(f.severity == .fail and f.code == code);
    return n;
}

/// The single `truncated_stream` FAIL among `items`, at `end`, not exact.
fn expectTruncatedAtEnd(items: []const jpegz.Finding, end: usize) !void {
    var hits: usize = 0;
    for (items) |f| if (f.code == .truncated_stream) {
        hits += 1;
        try std.testing.expect(f.severity == .fail);
        try std.testing.expectEqual(@as(?u64, end), f.offset);
        try std.testing.expect(!f.offset_is_exact);
    };
    try std.testing.expectEqual(@as(usize, 1), hits);
}

test "sequential: data ending after the scan with no marker keeps the picture" {
    const allocator = std.testing.allocator;
    const n = sequential.len;
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xd9 }, sequential[n - 2 ..]);
    const data = try allocator.dupe(u8, sequential);
    defer allocator.free(data);
    data[n - 2] = 0x64; // the EOI's 0xFF, damaged as in mutant t0374

    var pristine = try jpegz.decode(allocator, sequential);
    defer pristine.deinit(allocator);
    try std.testing.expectError(error.BackendError, jpegz.decode(allocator, data));
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    try std.testing.expectEqualSlices(u8, pristine.pixels, image.pixels);
    try expectTruncatedAtEnd(sink.items(), n);
}

/// 8x8 gray progressive frame (after validate_walker_rules' construction):
/// DC code 0 means category 0; AC code 0 means `ac0`, code 10 means EOB.
/// A DC first scan coding 0, then an AC first scan with point transform
/// `al` whose data follows.
fn progressive(comptime ac0: u8, comptime al: u8, comptime ac_data: []const u8) []const u8 {
    return &([_]u8{ 0xff, 0xd8, 0xff, 0xdb, 0, 67, 0 } ++ ([_]u8{16} ** 64) ++
        [_]u8{ 0xff, 0xc2, 0, 11, 8, 0, 8, 0, 8, 1, 1, 0x11, 0 } ++
        [_]u8{ 0xff, 0xc4, 0, 20, 0x00, 1 } ++ ([_]u8{0} ** 15) ++ [_]u8{0} ++
        [_]u8{ 0xff, 0xc4, 0, 21, 0x10, 1, 1 } ++ ([_]u8{0} ** 14) ++ [_]u8{ ac0, 0x00 } ++
        [_]u8{ 0xff, 0xda, 0, 8, 1, 1, 0, 0, 0, 0, 0x7f } ++
        [_]u8{ 0xff, 0xda, 0, 8, 1, 1, 0, 1, 63, al } ++ ac_data[0..ac_data.len].*);
}

test "progressive: an EOB run past the scan's last block abandons the scan, and the picture is kept" {
    const allocator = std.testing.allocator;
    // AC code 0 is EOB1 (0x10): with its extra bit 0 the run is 2 blocks,
    // one more than the frame's single block. Then 1-padding, and an AC
    // refinement of the band (Ah = 1, Al = 0), which is not judged: the
    // abandoned scan leaves its coefficient history unknown.
    const refine_at = progressive(0x10, 1, &.{0x3f}).len;
    const data = progressive(0x10, 1, &.{ 0x3f, 0xff, 0xda, 0, 8, 1, 1, 0, 1, 63, 0x10, 0x00, 0xff, 0xd9 });
    try std.testing.expectError(error.BackendError, jpegz.decode(allocator, data));
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    for (image.pixels) |p| try std.testing.expectEqual(@as(u8, 128), p);
    try std.testing.expectEqual(@as(usize, 1), countFails(sink.items(), .entropy_decode_invalid));
    for (sink.items()) |f| if (f.severity == .fail) {
        try std.testing.expectEqualStrings("scan end: EOB run continues past the scan's last block", f.detail.?);
    };
    var not_judged: usize = 0;
    for (sink.items()) |f| if (f.code == .scan_not_judged) {
        not_judged += 1;
        try std.testing.expectEqual(@as(?u64, refine_at), f.offset);
    };
    try std.testing.expectEqual(@as(usize, 1), not_judged);
}

test "progressive: data ending after a scan with no marker keeps the picture" {
    const allocator = std.testing.allocator;
    // The AC scan's EOB, its padding, then one stray byte and no marker.
    const data = progressive(0xf0, 0, &.{ 0xbf, 0x12 });
    try std.testing.expectError(error.TruncatedStream, jpegz.decode(allocator, data));
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    for (image.pixels) |p| try std.testing.expectEqual(@as(u8, 128), p);
    try expectTruncatedAtEnd(sink.items(), data.len);
}

test "progressive: stray bytes then no marker after a scan: both faults are recorded, and the picture kept" {
    const allocator = std.testing.allocator;
    // Two stray bytes after the AC scan's EOB and padding, as when the
    // EOI's 0xFF is damaged (mutant t0558): the scan-end entropy fault,
    // then the truncation, which one stray byte alone would not reach.
    const data = progressive(0xf0, 0, &.{ 0xbf, 0x12, 0xd9 });
    try std.testing.expectError(error.BackendError, jpegz.decode(allocator, data));
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    for (image.pixels) |p| try std.testing.expectEqual(@as(u8, 128), p);
    try std.testing.expectEqual(@as(usize, 1), countFails(sink.items(), .huffman_table_corrupt));
    try expectTruncatedAtEnd(sink.items(), data.len);
}

test "sequential: an AC symbol T.81 leaves undefined is recorded at its code, and the rest of the scan abandoned" {
    const allocator = std.testing.allocator;
    // 8x8 gray baseline frame: DC code 0 means category 0; AC code 0 is
    // 0x30 (run 3, size 0, undefined: size 0 means EOB or ZRL only), code
    // 10 is EOB. The scan codes DC 0 then the undefined symbol.
    const head = [_]u8{ 0xff, 0xd8, 0xff, 0xdb, 0, 67, 0 } ++ ([_]u8{16} ** 64) ++
        [_]u8{ 0xff, 0xc0, 0, 11, 8, 0, 8, 0, 8, 1, 1, 0x11, 0 } ++
        [_]u8{ 0xff, 0xc4, 0, 20, 0x00, 1 } ++ ([_]u8{0} ** 15) ++ [_]u8{0} ++
        [_]u8{ 0xff, 0xc4, 0, 21, 0x10, 1, 1 } ++ ([_]u8{0} ** 14) ++ [_]u8{ 0x30, 0x00 } ++
        [_]u8{ 0xff, 0xda, 0, 8, 1, 1, 0, 0, 63, 0 };
    const data = head ++ [_]u8{ 0x3f, 0xff, 0xd9 };
    try std.testing.expectError(error.BackendError, jpegz.decode(allocator, &data));
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, &data, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    for (image.pixels) |p| try std.testing.expectEqual(@as(u8, 128), p);
    var hits: usize = 0;
    for (sink.items()) |f| if (f.severity == .fail) {
        hits += 1;
        try std.testing.expectEqual(jpegz.FindingCode.huffman_table_corrupt, f.code);
        // The AC code begins in the first entropy byte (after DC's one bit).
        try std.testing.expectEqual(@as(?u64, head.len), f.offset);
        try std.testing.expect(f.offset_is_exact);
        try std.testing.expectEqualStrings("AC symbol 0x30 (run 3, size 0) is undefined in sequential coding (T.81 F.1.2.2)", f.detail.?);
    };
    try std.testing.expectEqual(@as(usize, 1), hits);
}
