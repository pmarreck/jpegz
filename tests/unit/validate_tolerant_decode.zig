//! Tolerant decoding past invalid scan headers (owner, 2026-11-28: "yes to
//! this", on tolerant decoding keeping going as validation does). With
//! `lenient = true`, a decoder that cannot use a scan's header records the
//! fault with the code, offset and text the validator gives it, skips the
//! scan and keeps decoding: progressive Huffman, progressive arithmetic and
//! multi-scan sequential frames. Refinements of what a skipped scan sets are
//! skipped too (INFO 76). A strict decode still fails at the scan.
//!
//! Pixel oracle: decoding past the skipped scans must equal decoding the
//! same file with those scans cut out (by libjpeg-turbo too, for sequential
//! frames; see the progressive test for why not there).

const std = @import("std");
const jpegz = @import("jpegz");
const withoutDht = @import("validate_helpers_1.zig").withoutDht;

/// SOS marker offsets in file order (a stuffed entropy byte is never
/// followed by 0xDA).
fn sosOffsets(data: []const u8, out: []usize) usize {
    var n: usize = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, data, from, &.{ 0xff, 0xda })) |at| : (from = at + 2) {
        out[n] = at;
        n += 1;
    }
    return n;
}

/// The offset of the marker after the scan whose SOS marker is at `sos`:
/// past its header (by length) and its entropy data.
fn scanEnd(data: []const u8, sos: usize) usize {
    var p = sos + 2 + ((@as(usize, data[sos + 2]) << 8) | data[sos + 3]);
    while (p + 1 < data.len) : (p += 1) {
        if (data[p] != 0xff) continue;
        const m = data[p + 1];
        if (m == 0x00 or m == 0xff or (m >= 0xd0 and m <= 0xd7)) continue;
        return p;
    }
    return data.len;
}

/// `data` without the scans (SOS segment and entropy data) at `cut`, which
/// is in file order. Tables and other segments between scans stay.
fn cutScans(allocator: std.mem.Allocator, data: []const u8, cut: []const usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var from: usize = 0;
    for (cut) |sos| {
        try out.appendSlice(allocator, data[from..sos]);
        from = scanEnd(data, sos);
    }
    try out.appendSlice(allocator, data[from..]);
    return out.toOwnedSlice(allocator);
}

fn fails(items: []const jpegz.Finding, out: []jpegz.Finding) usize {
    var n: usize = 0;
    for (items) |f| if (f.severity == .fail) {
        out[n] = f;
        n += 1;
    };
    return n;
}

/// The validator's first FAIL inside the scan header that starts at `sos`.
fn headerFail(report: jpegz.ValidationReport, data: []const u8, sos: usize) ?jpegz.Finding {
    const end = sos + 2 + ((@as(usize, data[sos + 2]) << 8) | data[sos + 3]);
    for (report.findings.items) |f| {
        const at = f.offset orelse continue;
        if (f.severity == .fail and at >= sos and at < end) return f;
    }
    return null;
}

fn expectSameFinding(want: jpegz.Finding, got: jpegz.Finding) !void {
    errdefer std.debug.print("validator {t} @{?d} exact={} \"{s}\"; decoder {t} @{?d} exact={} \"{s}\"\n", .{ want.code, want.offset, want.offset_is_exact, want.detail orelse "", got.code, got.offset, got.offset_is_exact, got.detail orelse "" });
    try std.testing.expectEqual(want.code, got.code);
    try std.testing.expectEqual(want.offset, got.offset);
    try std.testing.expectEqual(want.offset_is_exact, got.offset_is_exact);
    try std.testing.expectEqualStrings(want.detail.?, got.detail.?);
}

test "tolerant decoding skips an invalid progressive scan and keeps decoding" {
    const allocator = std.testing.allocator;
    // Ten scans: DC first; Y 1..5; Cr; Cb; Y 6..63; Y 1..63 refining; DC
    // refining; Cr, Cb and Y 1..63 refining.
    for ([_][]const u8{
        @embedFile("fixtures/huffman_restart_32x32_rgb420_progressive_1b.jpg"),
        @embedFile("fixtures/arith_restart_32x32_rgb420_progressive_1b.jpg"),
    }, 0..) |fixture, fi| {
        errdefer std.debug.print("fixture {d}\n", .{fi});
        var sos: [16]usize = undefined;
        try std.testing.expectEqual(@as(usize, 10), sosOffsets(fixture, &sos));
        // Scan 4 (Y 6..63) names AC table 5.
        const data = try allocator.dupe(u8, fixture);
        defer allocator.free(data);
        data[sos[4] + 6] = 0x05;
        try std.testing.expectError(error.InvalidMarker, jpegz.decode(allocator, data));

        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
        defer image.deinit(allocator);
        var report = try jpegz.validate(allocator, data);
        defer report.deinit(allocator);
        var got: [8]jpegz.Finding = undefined;
        try std.testing.expectEqual(@as(usize, 1), fails(sink.items(), &got));
        try expectSameFinding(headerFail(report, data, sos[4]).?, got[0]);
        // The Y refinements over 1..63 (scans 5 and 9) are not judged.
        var notes: usize = 0;
        for (sink.items()) |f| if (f.code == .scan_not_judged) {
            try std.testing.expect(f.offset == sos[5] or f.offset == sos[9]);
            notes += 1;
        };
        try std.testing.expectEqual(@as(usize, 2), notes);

        // libjpeg-turbo cannot serve here: it smooths blocks whose first AC
        // coefficients are not fully refined (decompress_smooth_data), which
        // jpegz does not implement, so the cut file differs there already.
        const cut = try cutScans(allocator, fixture, &.{ sos[4], sos[5], sos[9] });
        defer allocator.free(cut);
        var ours = try jpegz.decode(allocator, cut);
        defer ours.deinit(allocator);
        try std.testing.expectEqualSlices(u8, ours.pixels, image.pixels);
    }
}

test "tolerant decoding skips an invalid sequential scan and keeps decoding" {
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/seq_16x16_3scan.jpg"); // Y, Cb, Cr scans
    var sos: [16]usize = undefined;
    try std.testing.expectEqual(@as(usize, 3), sosOffsets(fixture, &sos));
    const data = try allocator.dupe(u8, fixture);
    defer allocator.free(data);
    data[sos[1] + 6] = 0x55; // the Cb scan names DC and AC table 5
    try std.testing.expectError(error.InvalidMarker, jpegz.decode(allocator, data));

    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    var got: [8]jpegz.Finding = undefined;
    try std.testing.expectEqual(@as(usize, 1), fails(sink.items(), &got));
    try expectSameFinding(headerFail(report, data, sos[1]).?, got[0]);

    // libjpeg-turbo decodes the frame without its Cb scan, Cb left zero.
    const cut = try cutScans(allocator, fixture, &.{sos[1]});
    defer allocator.free(cut);
    var oracle = try jpegz.internal.wrapperDecode(allocator, cut);
    defer oracle.deinit(allocator);
    try std.testing.expectEqualSlices(u8, oracle.pixels, image.pixels);
}

test "a tolerant decode names each header fault as the validator does" {
    // One progressive scan header, damaged one field at a time.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/huffman_restart_32x32_rgb420_progressive_1b.jpg");
    var sos: [16]usize = undefined;
    _ = sosOffsets(fixture, &sos);
    const s = sos[4]; // FF DA, Ls, Ns=1, Cs, Td/Ta, Ss=6, Se=63, Ah/Al=0x02
    const Edit = struct { at: usize, value: u8, what: []const u8 };
    for ([_]Edit{
        .{ .at = s + 4, .value = 0, .what = "Ns 0" },
        .{ .at = s + 4, .value = 5, .what = "Ns 5" },
        .{ .at = s + 3, .value = 10, .what = "length 10" },
        .{ .at = s + 5, .value = 9, .what = "undeclared Cs" },
        .{ .at = s + 6, .value = 0x05, .what = "Ta 5" },
        .{ .at = s + 8, .value = 70, .what = "Se 70" },
        .{ .at = s + 7, .value = 0, .what = "Ss 0 with Se 63" },
        .{ .at = s + 9, .value = 0x0e, .what = "Al 14" },
    }) |edit| {
        errdefer std.debug.print("edit: {s}\n", .{edit.what});
        const data = try allocator.dupe(u8, fixture);
        defer allocator.free(data);
        data[edit.at] = edit.value;
        var report = try jpegz.validate(allocator, data);
        defer report.deinit(allocator);
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
        defer image.deinit(allocator);
        var got: [8]jpegz.Finding = undefined;
        try std.testing.expect(fails(sink.items(), &got) >= 1);
        try expectSameFinding(headerFail(report, data, s).?, got[0]);
    }
}

test "a tolerant decode reports the first scan naming an undefined table, as the walker does" {
    // A progressive file without DHT: no K.3 fallback applies, so the first
    // scan that needs a table gets FAIL 69 at its Td/Ta byte; later ones
    // are not judged (76), and the DC refinements still decode.
    const allocator = std.testing.allocator;
    const bare = try withoutDht(allocator, @embedFile("fixtures/progressive_32x32_gray_dri.jpg"), null);
    defer allocator.free(bare);
    var report = try jpegz.validate(allocator, bare);
    defer report.deinit(allocator);
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, bare, .{ .lenient = true, .findings_sink = &sink });
    defer image.deinit(allocator);
    var got: [8]jpegz.Finding = undefined;
    try std.testing.expectEqual(@as(usize, 1), fails(sink.items(), &got));
    var want: ?jpegz.Finding = null;
    for (report.findings.items) |f| if (f.code == .huffman_tables_missing) {
        want = f;
    };
    try expectSameFinding(want.?, got[0]);
    var notes: usize = 0;
    for (sink.items()) |f| notes += @intFromBool(f.code == .scan_not_judged);
    try std.testing.expect(notes > 0);
    try std.testing.expectError(error.InvalidMarker, jpegz.decode(allocator, bare));
}
