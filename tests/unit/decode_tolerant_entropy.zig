//! Tolerant decoding past damage inside a scan's entropy data (owner,
//! 2026-11-28: "yes, we want tolerant decoding to keep going. That's
//! literally what the word tolerant means."). With `lenient = true`, a fault
//! inside a restart interval records its FAIL and abandons only the rest of
//! that interval: its blocks stay zero (solid gray, as libjpeg-turbo leaves
//! data it runs out of) and decoding resumes at the next restart marker, or
//! after the scan when none follows. A strict decode still fails.
//!
//! Oracle: the damaged interval starts with sixteen 1 bits, which no
//! Huffman code can begin (T.81 C: all-1 codes are reserved), so the fault
//! lies at its first code. The tolerant decode must then equal
//! libjpeg-turbo's decode of the same file whose interval instead codes
//! every block as DC difference 0 and EOB, which is all zero after a
//! restart.

const std = @import("std");
const jpegz = @import("jpegz");

// Shared with the other tolerant-decoding tests.
const Parsed = @import("tolerant_helpers.zig").Parsed;
const interval = @import("tolerant_helpers.zig").interval;
const Bits = @import("tolerant_helpers.zig").Bits;
const splice = @import("tolerant_helpers.zig").splice;

test "a tolerant decode abandons a damaged restart interval and resumes at the next" {
    const allocator = std.testing.allocator;
    const Case = struct { data: []const u8, scan: usize, interval: usize };
    for ([_]Case{
        .{ .data = @embedFile("fixtures/baseline_128x128_dri4.jpg"), .scan = 0, .interval = 0 },
        .{ .data = @embedFile("fixtures/baseline_128x128_dri4.jpg"), .scan = 0, .interval = 17 },
        .{ .data = @embedFile("fixtures/baseline_128x128_dri4.jpg"), .scan = 0, .interval = 63 }, // the last
        .{ .data = @embedFile("fixtures/seq_17x13_420_y_cbcr_rst.jpg"), .scan = 0, .interval = 4 }, // Y blocks
        .{ .data = @embedFile("fixtures/seq_17x13_420_y_cbcr_rst.jpg"), .scan = 1, .interval = 1 }, // Cb, Cr
    }, 0..) |c, ci| {
        errdefer std.debug.print("case {d}\n", .{ci});
        const p = Parsed.of(c.data);
        const s = p.scans[c.scan];
        const span = interval(c.data, s.entropy, c.interval);
        const geometry = p.mcus(s);
        const in_interval = @min(p.restart, geometry.count - c.interval * p.restart);

        var bits: Bits = .{};
        defer bits.out.deinit(allocator);
        for (0..in_interval) |_| for (0..s.comps.len / 2) |j| for (0..geometry.blocks[j]) |_| {
            try bits.put(allocator, s.zero_dc[j].?);
            try bits.put(allocator, s.eob[j].?);
        };
        const zero_blocks = try bits.finish(allocator);
        defer allocator.free(zero_blocks);
        const expected = try splice(allocator, c.data, span, zero_blocks);
        defer allocator.free(expected);
        const damaged = try splice(allocator, c.data, span, &.{ 0xff, 0x00, 0xff, 0x00 });
        defer allocator.free(damaged);

        if (jpegz.decode(allocator, damaged)) |img| {
            var i = img;
            i.deinit(allocator);
            return error.TestExpectedStrictFailure;
        } else |_| {}
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var got = try jpegz.decodeWithOptions(allocator, damaged, .{ .lenient = true, .findings_sink = &sink });
        defer got.deinit(allocator);
        var oracle = try jpegz.internal.wrapperDecode(allocator, expected);
        defer oracle.deinit(allocator);
        try std.testing.expectEqualSlices(u8, oracle.pixels, got.pixels);

        // One FAIL, at the interval's first code.
        var fails: usize = 0;
        for (sink.items()) |f| if (f.severity == .fail) {
            fails += 1;
            try std.testing.expectEqual(jpegz.FindingCode.entropy_decode_invalid, f.code);
            try std.testing.expectEqual(@as(?u64, span[0]), f.offset);
            try std.testing.expect(f.offset_is_exact);
        };
        try std.testing.expectEqual(@as(usize, 1), fails);
    }
}

test "a tolerant decode moves past bytes after a scan's last MCU to the next marker" {
    // Whole bytes after valid padding are FAIL 8 at the first of them. Every
    // MCU decoded before them, so the picture is the clean file's, and a
    // later scan of the frame still decodes.
    const allocator = std.testing.allocator;
    const Case = struct { data: []const u8, scan: usize };
    for ([_]Case{
        .{ .data = @embedFile("fixtures/baseline_128x128_dri4.jpg"), .scan = 0 }, // before EOI
        .{ .data = @embedFile("fixtures/seq_17x13_420_y_cbcr_rst.jpg"), .scan = 0 }, // before the next scan
    }, 0..) |c, ci| {
        errdefer std.debug.print("case {d}\n", .{ci});
        const p = Parsed.of(c.data);
        const s = p.scans[c.scan];
        // The scan's last interval ends at the marker after the scan.
        var last: usize = 0;
        while (true) : (last += 1) {
            const span = interval(c.data, s.entropy, last);
            if (c.data[span[1] + 1] < 0xd0 or c.data[span[1] + 1] > 0xd7) break;
        }
        const end = interval(c.data, s.entropy, last)[1];
        const damaged = try std.mem.concat(allocator, u8, &.{ c.data[0..end], &.{ 0x12, 0x34, 0x56 }, c.data[end..] });
        defer allocator.free(damaged);

        if (jpegz.decode(allocator, damaged)) |img| {
            var i = img;
            i.deinit(allocator);
            return error.TestExpectedStrictFailure;
        } else |_| {}
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var got = try jpegz.decodeWithOptions(allocator, damaged, .{ .lenient = true, .findings_sink = &sink });
        defer got.deinit(allocator);
        var clean = try jpegz.internal.wrapperDecode(allocator, c.data);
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
}

test "moving past bytes after zero padding still records them as a fault" {
    // Single-byte damage found by a mutation sweep: the scan's data ends
    // early in all-zero pad bits (a known encoder defect), and whole bytes
    // follow before the marker. Moving past them must not leave only the
    // known-defect note: the bytes are FAIL 8, and validation stays corrupt.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/seq_23x19_rgb12_420_3scan.jpg");
    for ([_][2]u16{ .{ 626, 0x82 }, .{ 682, 0xe9 } }) |m| {
        errdefer std.debug.print("damage at {d}\n", .{m[0]});
        const data = try allocator.dupe(u8, fixture);
        defer allocator.free(data);
        data[m[0]] = @intCast(m[1]);
        var report = try jpegz.validate(allocator, data);
        defer report.deinit(allocator);
        var fail8: usize = 0;
        for (report.findings.items) |f| fail8 += @intFromBool(f.severity == .fail and f.code == .extraneous_bytes_before_marker);
        try std.testing.expectEqual(@as(usize, 1), fail8);
        try std.testing.expect(!report.isValid());
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var image = try jpegz.decodeWithOptions(allocator, data, .{ .lenient = true, .findings_sink = &sink });
        defer image.deinit(allocator);
        var fails: usize = 0;
        for (sink.items()) |f| fails += @intFromBool(f.severity == .fail and f.code == .extraneous_bytes_before_marker);
        try std.testing.expectEqual(@as(usize, 1), fails);
    }
}

fn cutScans(allocator: std.mem.Allocator, data: []const u8, p: *const Parsed, cut: []const usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var from: usize = 0;
    for (cut) |s| {
        // From the SOS marker to the marker after its entropy data.
        const sos = std.mem.lastIndexOf(u8, data[0..p.scans[s].entropy], &.{ 0xff, 0xda }).?;
        try out.appendSlice(allocator, data[from..sos]);
        var e = p.scans[s].entropy;
        while (!(data[e] == 0xff and data[e + 1] != 0 and (data[e + 1] < 0xd0 or data[e + 1] > 0xd7))) e += 1;
        from = e;
    }
    try out.appendSlice(allocator, data[from..]);
    return out.toOwnedSlice(allocator);
}

test "a tolerant progressive decode abandons a damaged interval and skips the refinements that depend on it" {
    // Ten scans, a restart every MCU (every block in one-component scans):
    // DC first; Y 1..5; Cr; Cb; Y 6..63; Y 1..63 refining; DC refining; Cr,
    // Cb and Y refining. The damaged interval re-encodes as empty in the
    // expected file: DC difference 0 for a DC scan, EOB for an AC scan.
    // libjpeg-turbo smooths blocks whose low AC coefficients are not fully
    // refined, which jpegz does not, so it judges coefficients: it must agree
    // with jpegz's strict decode of the expected file, whose pixels the
    // tolerant decode of the damaged file must then match.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/huffman_restart_32x32_rgb420_progressive_1b.jpg");
    const p = Parsed.of(fixture);
    try std.testing.expectEqual(@as(usize, 10), p.ns);
    const Case = struct { scan: usize, interval: usize, cut: []const usize, notes: usize };
    for ([_]Case{
        .{ .scan = 1, .interval = 9, .cut = &.{ 5, 9 }, .notes = 2 }, // Y 1..5: both Y refinements
        .{ .scan = 2, .interval = 3, .cut = &.{7}, .notes = 1 }, // Cr: its refinement
    }, 0..) |c, ci| {
        errdefer std.debug.print("case {d}\n", .{ci});
        const s = p.scans[c.scan];
        const span = interval(fixture, s.entropy, c.interval);
        const geometry = p.mcus(s);
        var bits: Bits = .{};
        defer bits.out.deinit(allocator);
        for (0..@min(p.restart, geometry.count - c.interval * p.restart)) |_| for (0..s.comps.len / 2) |j| for (0..geometry.blocks[j]) |_| {
            try bits.put(allocator, s.eob[j].?);
        };
        const empty = try bits.finish(allocator);
        defer allocator.free(empty);
        const repaired = try splice(allocator, fixture, span, empty);
        defer allocator.free(repaired);
        const rp = Parsed.of(repaired);
        const expected = try cutScans(allocator, repaired, &rp, c.cut);
        defer allocator.free(expected);
        const damaged = try splice(allocator, fixture, span, &.{ 0xff, 0x00, 0xff, 0x00 });
        defer allocator.free(damaged);

        // The two decoders agree on the expected file's coefficients (in
        // builds with the libjpeg-turbo oracle).
        if (comptime @hasDecl(jpegz.internal.WrapperCoefDump, "deinit")) {
            var theirs = try jpegz.internal.wrapperDumpCoefs(allocator, expected);
            defer theirs.deinit(allocator);
            var ours = try jpegz.internal.progressiveDecodeAndDumpCoefs(allocator, expected);
            defer ours.deinit(allocator);
            for (0..3) |k| try std.testing.expectEqualSlices(i16, theirs.coefs[k], ours.coefs[k]);
        }

        if (jpegz.decode(allocator, damaged)) |img| {
            var i = img;
            i.deinit(allocator);
            return error.TestExpectedStrictFailure;
        } else |_| {}
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var got = try jpegz.decodeWithOptions(allocator, damaged, .{ .lenient = true, .findings_sink = &sink });
        defer got.deinit(allocator);
        var want = try jpegz.decode(allocator, expected);
        defer want.deinit(allocator);
        try std.testing.expectEqualSlices(u8, want.pixels, got.pixels);

        var fails: usize = 0;
        var notes: usize = 0;
        for (sink.items()) |f| {
            if (f.severity == .fail) {
                fails += 1;
                try std.testing.expectEqual(jpegz.FindingCode.entropy_decode_invalid, f.code);
                try std.testing.expectEqual(@as(?u64, span[0]), f.offset);
            }
            if (f.code == .scan_not_judged) {
                notes += 1;
                try std.testing.expectEqualStrings("scan not judged: it refines coefficients that a scan abandoned after a fault leaves incomplete", f.detail.?);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), fails);
        try std.testing.expectEqual(c.notes, notes);
    }
}

test "a damaged DC interval does not stop the DC refinements" {
    // A DC refinement adds one bit per block whatever the block's DC value,
    // so abandoning part of a DC first scan leaves later scans judged. The
    // fixture's DC tables code no difference 0, so no expected file can be
    // encoded here; the AC cases above check the pixels.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/huffman_restart_32x32_rgb420_progressive_1b.jpg");
    const p = Parsed.of(fixture);
    const span = interval(fixture, p.scans[0].entropy, 2);
    const damaged = try splice(allocator, fixture, span, &.{ 0xff, 0x00, 0xff, 0x00 });
    defer allocator.free(damaged);
    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var got = try jpegz.decodeWithOptions(allocator, damaged, .{ .lenient = true, .findings_sink = &sink });
    defer got.deinit(allocator);
    var fails: usize = 0;
    for (sink.items()) |f| {
        try std.testing.expect(f.code != .scan_not_judged);
        if (f.severity != .fail) continue;
        fails += 1;
        try std.testing.expectEqual(@as(?u64, span[0]), f.offset);
    }
    try std.testing.expectEqual(@as(usize, 1), fails);
}

test "a tolerant progressive decode moves past bytes after a scan's last block" {
    // FAIL 8 at the first byte; every block decoded before them, so the
    // picture is the clean file's.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/huffman_restart_32x32_rgb420_progressive_1b.jpg");
    const p = Parsed.of(fixture);
    for ([_]usize{ 0, 4, 9 }) |scan| {
        errdefer std.debug.print("scan {d}\n", .{scan});
        var e = p.scans[scan].entropy;
        while (!(fixture[e] == 0xff and fixture[e + 1] != 0 and (fixture[e + 1] < 0xd0 or fixture[e + 1] > 0xd7))) e += 1;
        const damaged = try std.mem.concat(allocator, u8, &.{ fixture[0..e], &.{ 0x12, 0x34 }, fixture[e..] });
        defer allocator.free(damaged);
        if (jpegz.decode(allocator, damaged)) |img| {
            var i = img;
            i.deinit(allocator);
            return error.TestExpectedStrictFailure;
        } else |_| {}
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
            try std.testing.expectEqual(@as(?u64, e), f.offset);
        };
        try std.testing.expectEqual(@as(usize, 1), fails);
    }
}
