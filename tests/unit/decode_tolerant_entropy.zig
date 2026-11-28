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

const Code = struct { bits: u16, len: u5 };

/// Canonical Huffman codes for one DHT table (T.81 C.2), by symbol.
const Table = struct {
    codes: [256]?Code = [_]?Code{null} ** 256,

    fn parse(counts: []const u8, symbols: []const u8) Table {
        var t: Table = .{};
        var code: u16 = 0;
        var k: usize = 0;
        for (counts, 1..) |n, len| {
            for (0..n) |_| {
                t.codes[symbols[k]] = .{ .bits = code, .len = @intCast(len) };
                code += 1;
                k += 1;
            }
            code <<= 1;
        }
        return t;
    }
};

const Scan = struct {
    /// Offset of the first entropy byte.
    entropy: usize,
    comps: []const u8,
    tables: [4]u8,
    /// For each scan component, the codes of DC difference 0 and of EOB in
    /// the tables in force at this scan (progressive files redefine them).
    zero_dc: [4]?Code = .{ null, null, null, null },
    eob: [4]?Code = .{ null, null, null, null },
};

/// The parts of a baseline file the encoder below needs.
const Parsed = struct {
    dc: [4]Table = .{ .{}, .{}, .{}, .{} },
    ac: [4]Table = .{ .{}, .{}, .{}, .{} },
    width: usize = 0,
    height: usize = 0,
    ids: [4]u8 = undefined,
    sampling: [4][2]usize = undefined,
    nf: usize = 0,
    restart: usize = 0,
    scans: [16]Scan = undefined,
    ns: usize = 0,

    fn of(data: []const u8) Parsed {
        var p: Parsed = .{};
        var pos: usize = 2;
        while (pos + 4 <= data.len) {
            const marker = data[pos + 1];
            const len = (@as(usize, data[pos + 2]) << 8) | data[pos + 3];
            const body = data[pos + 4 .. pos + 2 + len];
            switch (marker) {
                0xc0, 0xc1, 0xc2 => {
                    p.height = (@as(usize, body[1]) << 8) | body[2];
                    p.width = (@as(usize, body[3]) << 8) | body[4];
                    p.nf = body[5];
                    for (0..p.nf) |c| {
                        p.ids[c] = body[6 + 3 * c];
                        p.sampling[c] = .{ body[7 + 3 * c] >> 4, body[7 + 3 * c] & 15 };
                    }
                },
                0xc4 => {
                    var q: usize = 0;
                    while (q < body.len) {
                        const counts = body[q + 1 .. q + 17];
                        var total: usize = 0;
                        for (counts) |n| total += n;
                        const t = Table.parse(counts, body[q + 17 .. q + 17 + total]);
                        if (body[q] >> 4 == 0) p.dc[body[q] & 15] = t else p.ac[body[q] & 15] = t;
                        q += 17 + total;
                    }
                },
                0xdd => p.restart = (@as(usize, body[0]) << 8) | body[1],
                0xda => {
                    const ns = body[0];
                    var s: Scan = .{ .entropy = pos + 2 + len, .comps = body[1 .. 1 + 2 * ns], .tables = undefined };
                    for (0..ns) |j| {
                        s.tables[j] = body[2 + 2 * j];
                        s.zero_dc[j] = p.dc[(s.tables[j] >> 4) & 3].codes[0];
                        s.eob[j] = p.ac[s.tables[j] & 3].codes[0x00];
                    }
                    p.scans[p.ns] = s;
                    p.ns += 1;
                    // Skip the entropy data to the next non-RST marker.
                    var e = s.entropy;
                    while (e + 1 < data.len and !(data[e] == 0xff and data[e + 1] != 0 and (data[e + 1] < 0xd0 or data[e + 1] > 0xd7))) e += 1;
                    pos = e;
                    continue;
                },
                0xd9 => break,
                else => {},
            }
            pos += 2 + len;
        }
        return p;
    }

    fn frameIndex(self: *const Parsed, id: u8) usize {
        for (self.ids[0..self.nf], 0..) |c, i| if (c == id) return i;
        unreachable;
    }

    /// MCUs in scan `s` and the blocks each codes, per scan component.
    fn mcus(self: *const Parsed, s: Scan) struct { count: usize, blocks: [4]usize } {
        var max_h: usize = 1;
        var max_v: usize = 1;
        for (self.sampling[0..self.nf]) |f| {
            max_h = @max(max_h, f[0]);
            max_v = @max(max_v, f[1]);
        }
        var blocks: [4]usize = .{ 1, 1, 1, 1 };
        const ns = s.comps.len / 2;
        if (ns == 1) {
            const f = self.sampling[self.frameIndex(s.comps[0])];
            const w = std.math.divCeil(usize, std.math.divCeil(usize, self.width * f[0], max_h) catch unreachable, 8) catch unreachable;
            const h = std.math.divCeil(usize, std.math.divCeil(usize, self.height * f[1], max_v) catch unreachable, 8) catch unreachable;
            return .{ .count = w * h, .blocks = blocks };
        }
        for (0..ns) |j| {
            const f = self.sampling[self.frameIndex(s.comps[2 * j])];
            blocks[j] = f[0] * f[1];
        }
        const cols = std.math.divCeil(usize, self.width, 8 * max_h) catch unreachable;
        const rows = std.math.divCeil(usize, self.height, 8 * max_v) catch unreachable;
        return .{ .count = cols * rows, .blocks = blocks };
    }
};

/// Start and end (the 0xFF of the marker after it) of interval `i` of the
/// scan whose entropy data starts at `entropy`.
fn interval(data: []const u8, entropy: usize, i: usize) [2]usize {
    var start = entropy;
    var n: usize = 0;
    var p = entropy;
    while (p + 1 < data.len) : (p += 1) {
        if (data[p] != 0xff or data[p + 1] == 0) continue;
        if (n == i) return .{ start, p };
        if (data[p + 1] < 0xd0 or data[p + 1] > 0xd7) unreachable;
        n += 1;
        start = p + 2;
        p += 1;
    }
    unreachable;
}

const Bits = struct {
    out: std.ArrayList(u8) = .empty,
    acc: u8 = 0,
    n: u4 = 0,

    fn put(self: *Bits, allocator: std.mem.Allocator, c: Code) !void {
        var i: u5 = c.len;
        while (i > 0) : (i -= 1) {
            self.acc = (self.acc << 1) | @as(u8, @intCast((c.bits >> @intCast(i - 1)) & 1));
            self.n += 1;
            if (self.n == 8) {
                try self.out.append(allocator, self.acc);
                if (self.acc == 0xff) try self.out.append(allocator, 0);
                self.acc = 0;
                self.n = 0;
            }
        }
    }

    fn finish(self: *Bits, allocator: std.mem.Allocator) ![]u8 {
        while (self.n != 0) try self.put(allocator, .{ .bits = 1, .len = 1 });
        return self.out.toOwnedSlice(allocator);
    }
};

fn splice(allocator: std.mem.Allocator, data: []const u8, span: [2]usize, with: []const u8) ![]u8 {
    return std.mem.concat(allocator, u8, &.{ data[0..span[0]], with, data[span[1]..] });
}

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
