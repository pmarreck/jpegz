//! Tolerant JPEG-LS decoding (owner, 2026-11-28: keep going). A fault
//! inside a scan's data records its finding and abandons the rest of that
//! restart interval, or of the scan without restarts. Each abandoned
//! sample is predicted from its neighbors by the MED predictor alone
//! (T.87 A.4.1). Decoding resumes after the next RSTm, where T.87
//! re-initializes the coding state, so every later interval decodes
//! exactly as in the intact stream. Strict decoding still fails.
//!
//! Oracles: the intact stream's decode outside the damaged interval
//! (exact), and a MED reference written from T.87 A.2.1's neighbor rules,
//! independent of the decoder's line buffers, inside it.

const std = @import("std");
const jpegz = @import("jpegz");
const conformance = @import("jpegls_conformance");

const rows_per_interval = 7; // the *_rm_7 streams

fn med(a: i32, b: i32, c: i32) i32 {
    if (c >= @max(a, b)) return @min(a, b);
    if (c <= @min(a, b)) return @max(a, b);
    return a + b - c;
}

/// Sample (x, y) of component `c` of an 8-bit interleaved image.
fn at(image: jpegz.Image, c: usize, x: usize, y: usize) i32 {
    return image.pixels[(y * image.width + x) * image.channels + c];
}

/// T.87 A.2.1 neighbors within a restart interval starting at row `ys`:
/// the row above the interval is zero; at x = 0, Ra is Rb and Rc is the
/// sample two rows up (the previous row's Ra), zero within the first two
/// rows of the interval.
fn predicted(image: jpegz.Image, c: usize, x: usize, y: usize, ys: usize) i32 {
    const above = y > ys;
    const rb: i32 = if (above) at(image, c, x, y - 1) else 0;
    const ra: i32 = if (x > 0) at(image, c, x - 1, y) else rb;
    const rc: i32 = if (x > 0)
        (if (above) at(image, c, x - 1, y - 1) else 0)
    else if (y >= ys + 2) at(image, c, 0, y - 2) else 0;
    return med(ra, rb, rc);
}

fn rowFollowsMed(image: jpegz.Image, c: usize, y: usize, ys: usize) bool {
    for (0..image.width) |x| if (at(image, c, x, y) != predicted(image, c, x, y, ys)) return false;
    return true;
}

fn rowEqual(a: jpegz.Image, b: jpegz.Image, y: usize) bool {
    const n = a.width * a.channels;
    return std.mem.eql(u8, a.pixels[y * n ..][0..n], b.pixels[y * n ..][0..n]);
}

/// The stream with eight bytes zeroed a quarter of the way into the
/// first scan's restart interval 1 (between its RST0 and RST1). Zeros
/// make a Golomb code with an overlong unary prefix; they cannot form a
/// marker.
fn damageInterval1(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    const data = try allocator.dupe(u8, src);
    const rst0 = std.mem.indexOf(u8, data, &.{ 0xff, 0xd0 }).?;
    const rst1 = rst0 + 2 + std.mem.indexOf(u8, data[rst0 + 2 ..], &.{ 0xff, 0xd1 }).?;
    const from = rst0 + 2 + (rst1 - rst0 - 2) / 4;
    @memset(data[from..][0..8], 0);
    return data;
}

fn expectTolerant(src: []const u8, damaged_component_only: bool) !void {
    const allocator = std.testing.allocator;
    const data = try damageInterval1(allocator, src);
    defer allocator.free(data);

    var pristine = try jpegz.decode(allocator, src);
    defer pristine.deinit(allocator);
    if (jpegz.decode(allocator, data)) |img| {
        var i = img;
        i.deinit(allocator);
        return error.TestExpectedStrictFailure;
    } else |_| {}
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    try std.testing.expectEqual(pristine.width, image.width);
    try std.testing.expectEqual(pristine.channels, image.channels);

    // One fault, recorded, and nothing else: the abandoned interval's end
    // is not checked (its bytes belong to the fault).
    try std.testing.expectEqual(@as(usize, 1), sink.items().len);
    try std.testing.expect(sink.items()[0].severity == .fail);

    // Every row outside interval 1 decodes exactly as in the intact stream.
    const ys = rows_per_interval;
    for (0..image.height) |y| {
        if (y >= ys and y < ys + rows_per_interval) continue;
        try std.testing.expect(rowEqual(pristine, image, y));
    }
    // Inside it, the rows after the fault follow the MED fill: a suffix of
    // the interval's rows, non-empty, starting below the interval's first
    // row, and not a constant fill (it inherits the image above).
    const c: usize = 0;
    var y0: usize = ys + rows_per_interval;
    while (y0 > ys and rowFollowsMed(image, c, y0 - 1, ys)) y0 -= 1;
    try std.testing.expect(y0 > ys and y0 < ys + rows_per_interval);
    var lo: i32 = 255;
    var hi: i32 = 0;
    for (y0..ys + rows_per_interval) |y| for (0..image.width) |x| {
        lo = @min(lo, at(image, c, x, y));
        hi = @max(hi, at(image, c, x, y));
    };
    try std.testing.expect(hi > 0 and lo < hi);
    // The other components of a one-scan-per-component frame are intact.
    if (damaged_component_only) for (0..image.height) |y| for (0..image.width) |x| for (1..image.channels) |k| {
        try std.testing.expectEqual(at(pristine, k, x, y), at(image, k, x, y));
    };
}

test "tolerant JPEG-LS, ILV none: a fault abandons only its restart interval" {
    if (!conformance.available) return error.SkipZigTest;
    try expectTolerant(conformance.test8_ilv_none_rm_7, true);
}

test "tolerant JPEG-LS, ILV line: a fault abandons only its restart interval" {
    if (!conformance.available) return error.SkipZigTest;
    try expectTolerant(conformance.test8_ilv_line_rm_7, false);
}

test "tolerant JPEG-LS, ILV sample: a fault abandons only its restart interval" {
    if (!conformance.available) return error.SkipZigTest;
    try expectTolerant(conformance.test8_ilv_sample_rm_7, false);
}

test "tolerant JPEG-LS without restarts: the rest of the scan is abandoned, and validation decodes on" {
    const allocator = std.testing.allocator;
    const src = @embedFile("fixtures/jpegls_4x4_gray8.jls");
    // Entropy data is bytes 25..46 (EOI at 46): all zeros fault at once.
    var data = src.*;
    @memset(data[25..46], 0);
    try std.testing.expectError(error.BackendError, jpegz.decode(allocator, &data));
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, &data, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    // The fault comes at the first sample, after a restart-like start with
    // zero neighbors: the MED fill is zero throughout.
    for (image.pixels) |p| try std.testing.expectEqual(@as(u8, 0), p);
    // The fault, and nothing else: the abandoned scan's end is not checked.
    try std.testing.expectEqual(@as(usize, 1), sink.items().len);
    try std.testing.expectEqual(jpegz.FindingCode.jpegls_golomb_code_invalid, sink.items()[0].code);
    try std.testing.expect(sink.items()[0].severity == .fail);

    var report = try jpegz.validate(allocator, &data);
    defer report.deinit(allocator);
    try std.testing.expect(report.codec_check == .decoded);
}

test "tolerant JPEG-LS restart boundaries: resync on a wrong RSTm, stop at a missing one" {
    if (!conformance.available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const src = conformance.test8_ilv_sample_rm_7;
    var pristine = try jpegz.decode(allocator, src);
    defer pristine.deinit(allocator);
    const rst0 = std.mem.indexOf(u8, src, &.{ 0xff, 0xd0 }).?;
    const rst1 = rst0 + 2 + std.mem.indexOf(u8, src[rst0 + 2 ..], &.{ 0xff, 0xd1 }).?;
    {
        // RST1 becomes RST3: FAIL 57 at it, then decoding resumes past it,
        // and every row decodes as in the intact stream.
        const data = try allocator.dupe(u8, src);
        defer allocator.free(data);
        data[rst1 + 1] = 0xd3;
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
        defer image.deinit(allocator);
        try std.testing.expectEqualSlices(u8, pristine.pixels, image.pixels);
        var hits: usize = 0;
        for (sink.items()) |f| if (f.severity == .fail) {
            hits += 1;
            try std.testing.expectEqual(jpegz.FindingCode.restart_marker_unexpected, f.code);
            try std.testing.expectEqual(@as(?u64, rst1), f.offset);
        };
        try std.testing.expectEqual(@as(usize, 1), hits);
    }
    {
        // RST1 becomes EOI: FAIL 56 at it; the scan's data ends there, so
        // rows from interval 2 on are filled, without further findings.
        const data = try allocator.dupe(u8, src);
        defer allocator.free(data);
        data[rst1 + 1] = 0xd9;
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
        defer image.deinit(allocator);
        for (0..2 * rows_per_interval) |y| try std.testing.expect(rowEqual(pristine, image, y));
        var missing: usize = 0;
        for (sink.items()) |f| missing += @intFromBool(f.severity == .fail and f.code == .restart_marker_missing);
        try std.testing.expectEqual(@as(usize, 1), missing);
    }
}

test "tolerant JPEG-LS: a scan naming an unspecified mapping table decodes unmapped" {
    const allocator = std.testing.allocator;
    // The CharLS fixture maps index i to 255 - i (TID 1); Tmi 2 names no
    // table. Its unmapped samples are the indices the scan codes.
    const src = @embedFile("fixtures/jpegls_16x16_gray8_mapping.jls");
    const data = try allocator.dupe(u8, src);
    defer allocator.free(data);
    try std.testing.expectEqual(@as(u8, 1), data[284]);
    data[284] = 2;
    try std.testing.expectError(error.BackendError, jpegz.decode(allocator, data));
    var mapped = try jpegz.decode(allocator, src);
    defer mapped.deinit(allocator);
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    for (mapped.pixels, image.pixels) |m, u| try std.testing.expectEqual(255 - m, u);
    try std.testing.expectEqual(@as(usize, 1), sink.items().len);
    try std.testing.expectEqual(jpegz.FindingCode.jpegls_mapping_table_undefined, sink.items()[0].code);
    try std.testing.expectEqual(@as(?u64, 284), sink.items()[0].offset);
}
