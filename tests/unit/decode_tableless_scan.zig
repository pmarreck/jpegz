//! A sequential scan that names a Huffman table no DHT segment defines
//! (owner, 2026-11-28: tolerant decoding keeps going). Its data cannot be
//! decoded, so a tolerant decode skips it, its blocks staying zero, and
//! decodes the scans around it. The first such scan is finding 69 at its
//! Td/Ta byte; a later one is not judged. Validation's walk reports the
//! first and the codec check skips it, so no untyped residue follows.
//! Strict decoding still fails.
//!
//! The fixture codes Y, Cb and Cr in three scans and defines Huffman
//! destinations 0 and 1 only, so a Td/Ta byte of 0x22 names undefined
//! tables.

const std = @import("std");
const jpegz = @import("jpegz");

const three_scans = @embedFile("fixtures/seq_16x16_3scan.jpg");

/// The SOS marker offsets of `data`, walking segments from SOI and each
/// scan's entropy data to the next marker that is not an RST.
fn scans(data: []const u8, out: *[4]usize) []usize {
    var n: usize = 0;
    var pos: usize = 2;
    while (pos + 4 <= data.len and n < out.len) {
        const m = data[pos + 1];
        if (m == 0xd9) break;
        const len = (@as(usize, data[pos + 2]) << 8) | data[pos + 3];
        if (m == 0xda) {
            out[n] = pos;
            n += 1;
        }
        pos += 2 + len;
        if (m == 0xda) while (!(data[pos] == 0xff and data[pos + 1] != 0 and (data[pos + 1] < 0xd0 or data[pos + 1] > 0xd7))) {
            pos += 1;
        };
    }
    return out[0..n];
}

/// The fixture with the Td/Ta byte of each listed scan (one component per
/// scan: FF DA Ls Ns Cs TdTa) set to 0x22.
fn tableless(allocator: std.mem.Allocator, which: []const usize) ![]u8 {
    var buf: [4]usize = undefined;
    const sos = scans(three_scans, &buf);
    try std.testing.expectEqual(@as(usize, 3), sos.len);
    const out = try allocator.dupe(u8, three_scans);
    for (which) |s| {
        try std.testing.expectEqual(@as(u8, 1), out[sos[s] + 4]);
        out[sos[s] + 6] = 0x22;
    }
    return out;
}

fn sosAt(s: usize) !usize {
    var buf: [4]usize = undefined;
    return scans(three_scans, &buf)[s];
}

/// Decode tolerantly (strict decoding must fail) and return the findings.
fn tolerant(allocator: std.mem.Allocator, data: []const u8) !jpegz.FindingsSink {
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

/// `items` holds exactly the expected findings, in any order.
fn expectFindings(items: []const jpegz.Finding, missing_at: usize, not_judged_at: ?usize) !void {
    var missing: usize = 0;
    var not_judged: usize = 0;
    for (items) |f| {
        if (f.code == .huffman_tables_missing) {
            try std.testing.expectEqual(jpegz.Severity.fail, f.severity);
            try std.testing.expectEqual(@as(?u64, missing_at), f.offset);
            try std.testing.expect(f.offset_is_exact);
            missing += 1;
        } else if (f.code == .scan_not_judged) {
            try std.testing.expectEqual(jpegz.Severity.info, f.severity);
            try std.testing.expectEqual(@as(?u64, not_judged_at orelse return error.TestUnexpectedNotJudged), f.offset);
            not_judged += 1;
        } else if (f.code == .jfif_metadata_present) {
            // Validation's INFO observation of the fixture's APP0.
        } else {
            std.debug.print("unexpected finding {t} @{?d}: {s}\n", .{ f.code, f.offset, f.detail orelse "" });
            return error.TestUnexpectedFinding;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), missing);
    try std.testing.expectEqual(@as(usize, @intFromBool(not_judged_at != null)), not_judged);
}

test "a first sequential scan naming an undefined table is skipped, and the others decode" {
    const allocator = std.testing.allocator;
    const data = try tableless(allocator, &.{0});
    defer allocator.free(data);
    var sink = try tolerant(allocator, data);
    defer sink.deinit();
    try expectFindings(sink.items(), try sosAt(0) + 6, null);
}

test "a later sequential scan naming an undefined table is skipped" {
    const allocator = std.testing.allocator;
    const data = try tableless(allocator, &.{1});
    defer allocator.free(data);
    var sink = try tolerant(allocator, data);
    defer sink.deinit();
    try expectFindings(sink.items(), try sosAt(1) + 6, null);
}

test "after the first scan naming an undefined table, another is not judged" {
    const allocator = std.testing.allocator;
    const data = try tableless(allocator, &.{ 1, 2 });
    defer allocator.free(data);
    var sink = try tolerant(allocator, data);
    defer sink.deinit();
    try expectFindings(sink.items(), try sosAt(1) + 6, try sosAt(2));
}

test "validation reports 69 and skips the scan, with no untyped residue" {
    const allocator = std.testing.allocator;
    const data = try tableless(allocator, &.{ 1, 2 });
    defer allocator.free(data);
    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    try std.testing.expectEqual(jpegz.Severity.fail, report.overall);
    try std.testing.expect(report.codec_check == .decoded);
    try expectFindings(report.findings.items, try sosAt(1) + 6, try sosAt(2));
}

test "a frame whose only scan names an undefined table decodes to its zero coefficients" {
    // One scan, Huffman destination 0 defined: pointing the scan at
    // destination 1 leaves nothing to decode. The tolerant decode still
    // returns the frame (zero coefficients: level 128 everywhere), and
    // validation reports 69 with no untyped residue.
    const allocator = std.testing.allocator;
    const gray = @embedFile("fixtures/baseline_4x4_grayscale.jpg");
    var buf: [4]usize = undefined;
    const sos = scans(gray, &buf);
    try std.testing.expectEqual(@as(usize, 1), sos.len);
    const data = try allocator.dupe(u8, gray);
    defer allocator.free(data);
    try std.testing.expectEqual(@as(u8, 0x00), data[sos[0] + 6]);
    data[sos[0] + 6] = 0x11;

    if (jpegz.decode(allocator, data)) |img| {
        var i = img;
        i.deinit(allocator);
        return error.TestExpectedStrictFailure;
    } else |_| {}
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 4), image.width);
    for (image.pixels) |p| try std.testing.expectEqual(@as(u8, 128), p);
    try expectFindings(sink.items(), sos[0] + 6, null);

    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    try std.testing.expect(report.codec_check == .decoded);
    try expectFindings(report.findings.items, sos[0] + 6, null);
}
