//! Finding 78 lossless_sample_out_of_range (validate, 2026-11-28; the
//! owner ruled it WARN): a lossless sample whose reconstruction, modulo
//! 2^16 (T.81 H.1.2), exceeds 2^P - 1. No conforming encoder writes one; a
//! Samsung Galaxy S23 DNG does. WARN once per scan, exact at the MCU of
//! the first such sample, with the component, value and count.
//!
//! Oracle: the test chooses every sample of every component plane, padding
//! included, derives the differences in raster order over whole planes and
//! encodes them in MCU order. The decoders reconstruct in MCU order, so the
//! samples they must reach are known before any decoding. A stream that
//! libjpeg-turbo wrote, given known samples, anchors the same rules.

const std = @import("std");
const jpegz = @import("jpegz");

const Layout = struct {
    width: usize,
    height: usize,
    precision: u8,
    pt: u4,
    predictor: u8,
    /// (H, V) for each component.
    sampling: []const [2]u8,
    /// Restart interval in MCU rows; 0 for none.
    restart_rows: usize,
};

fn predictor(sel: u8, a: i32, b: i32, c: i32) i32 {
    return switch (sel) {
        1 => a,
        2 => b,
        3 => c,
        4 => a + b - c,
        5 => a + ((b - c) >> 1),
        6 => b + ((a - c) >> 1),
        7 => (a + b) >> 1,
        else => unreachable,
    };
}

const BitWriter = struct {
    out: std.ArrayList(u8) = .empty,
    acc: u8 = 0,
    n: u4 = 0,

    fn bit(self: *BitWriter, allocator: std.mem.Allocator, b: u1) !void {
        self.acc = (self.acc << 1) | b;
        self.n += 1;
        if (self.n == 8) {
            try self.out.append(allocator, self.acc);
            if (self.acc == 0xff) try self.out.append(allocator, 0x00);
            self.acc = 0;
            self.n = 0;
        }
    }

    fn bits(self: *BitWriter, allocator: std.mem.Allocator, value: u32, count: u5) !void {
        var i: u5 = count;
        while (i > 0) : (i -= 1) try self.bit(allocator, @intCast((value >> (i - 1)) & 1));
    }

    fn pad(self: *BitWriter, allocator: std.mem.Allocator) !void {
        while (self.n != 0) try self.bit(allocator, 1);
    }

    /// One difference, modulo 2^16: a 5-bit code for its category
    /// (the table below), then its amplitude bits (T.81 H.1.2.2, F.1.2.1).
    fn diff(self: *BitWriter, allocator: std.mem.Allocator, d16: u16) !void {
        if (d16 == 0x8000) return self.bits(allocator, 16, 5);
        const d: i32 = if (d16 > 0x8000) @as(i32, d16) - 0x10000 else d16;
        const mag: u32 = @abs(d);
        const ssss: u5 = if (mag == 0) 0 else @intCast(32 - @clz(mag));
        try self.bits(allocator, ssss, 5);
        if (ssss > 0) try self.bits(allocator, @intCast(if (d > 0) d else d + (@as(i32, 1) << ssss) - 1), ssss);
    }
};

const Expected = struct { count: usize = 0, id: u8 = 0, value: u16 = 0, offset: usize = 0 };

/// A complete SOF3 file for `layout` whose plane samples are `targets`
/// (reduced, before the point transform), and what finding 78 must say.
const Built = struct { data: []u8, expected: Expected };

fn build(allocator: std.mem.Allocator, layout: Layout, targets: []const []const u16) !Built {
    const nc = layout.sampling.len;
    const interleaved = nc > 1;
    var max_h: usize = 1;
    var max_v: usize = 1;
    for (layout.sampling) |s| {
        max_h = @max(max_h, s[0]);
        max_v = @max(max_v, s[1]);
    }
    const columns = if (interleaved) std.math.divCeil(usize, layout.width, max_h) catch unreachable else layout.width;
    const rows = if (interleaved) std.math.divCeil(usize, layout.height, max_v) catch unreachable else layout.height;
    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(allocator);
    try head.appendSlice(allocator, &.{ 0xff, 0xd8, 0xff, 0xc3, 0, @intCast(8 + 3 * nc), layout.precision, @intCast(layout.height >> 8), @intCast(layout.height & 0xff), @intCast(layout.width >> 8), @intCast(layout.width & 0xff), @intCast(nc) });
    for (layout.sampling, 0..) |s, c| try head.appendSlice(allocator, &.{ @intCast(c + 1), (s[0] << 4) | s[1], 0 });
    // Categories 0..16 as the 5-bit codes 0..16.
    try head.appendSlice(allocator, &([_]u8{ 0xff, 0xc4, 0, 36, 0x00, 0, 0, 0, 0, 17 } ++ [_]u8{0} ** 11));
    for (0..17) |sym| try head.append(allocator, @intCast(sym));
    const restart = layout.restart_rows * columns;
    if (restart != 0) try head.appendSlice(allocator, &.{ 0xff, 0xdd, 0, 4, @intCast(restart >> 8), @intCast(restart & 0xff) });
    try head.appendSlice(allocator, &.{ 0xff, 0xda, 0, @intCast(6 + 2 * nc), @intCast(nc) });
    for (0..nc) |c| try head.appendSlice(allocator, &.{ @intCast(c + 1), 0x00 });
    try head.appendSlice(allocator, &.{ layout.predictor, 0, layout.pt });

    // Differences in raster order over each whole (padded) plane.
    const initial: i32 = @as(i32, 1) << @intCast(layout.precision - layout.pt - 1);
    const max: u32 = (@as(u32, 1) << @intCast(layout.precision - layout.pt)) - 1;
    var diffs: [4][]u16 = undefined;
    var dims: [4][4]usize = undefined; // padded width, padded height, image width, image height
    for (layout.sampling, 0..) |s, c| {
        const h: usize = if (interleaved) s[0] else 1;
        const v: usize = if (interleaved) s[1] else 1;
        const pw = columns * h;
        const ph = rows * v;
        dims[c] = .{ pw, ph, std.math.divCeil(usize, layout.width * h, if (interleaved) max_h else 1) catch unreachable, std.math.divCeil(usize, layout.height * v, if (interleaved) max_v else 1) catch unreachable };
        diffs[c] = try allocator.alloc(u16, pw * ph);
        const t = targets[c];
        for (0..ph) |y| for (0..pw) |x| {
            const first = if (layout.restart_rows == 0) y == 0 else y % (layout.restart_rows * v) == 0;
            const pred: i32 = if (first and x == 0) initial else if (first) t[y * pw + x - 1] else if (x == 0) t[(y - 1) * pw] else predictor(layout.predictor, t[y * pw + x - 1], t[(y - 1) * pw + x], t[(y - 1) * pw + x - 1]);
            diffs[c][y * pw + x] = @truncate(@as(u32, @bitCast(@as(i32, t[y * pw + x]) - pred)));
        };
    }
    defer for (diffs[0..nc]) |d| allocator.free(d);

    // MCU order, recording where each MCU's first bit lands.
    var bw: BitWriter = .{};
    defer bw.out.deinit(allocator);
    var expected: Expected = .{};
    var rst: u8 = 0;
    for (0..columns * rows) |mcu| {
        if (restart != 0 and mcu != 0 and mcu % restart == 0) {
            try bw.pad(allocator);
            try bw.out.appendSlice(allocator, &.{ 0xff, 0xd0 + rst });
            rst = (rst + 1) & 7;
        }
        const offset = head.items.len + bw.out.items.len;
        for (layout.sampling, 0..) |s, c| {
            const h: usize = if (interleaved) s[0] else 1;
            const v: usize = if (interleaved) s[1] else 1;
            for (0..h * v) |k| {
                const x = (mcu % columns) * h + k % h;
                const y = (mcu / columns) * v + k / h;
                try bw.diff(allocator, diffs[c][y * dims[c][0] + x]);
                const value = targets[c][y * dims[c][0] + x];
                if (value > max and x < dims[c][2] and y < dims[c][3]) {
                    if (expected.count == 0) expected = .{ .id = @intCast(c + 1), .value = value, .offset = offset };
                    expected.count += 1;
                }
            }
        }
    }
    try bw.pad(allocator);
    const data = try std.mem.concat(allocator, u8, &.{ head.items, bw.out.items, &.{ 0xff, 0xd9 } });
    return .{ .data = data, .expected = expected };
}

fn expectedDetail(buf: []u8, e: Expected, precision: u8, pt: u4) ![]const u8 {
    const bits = precision - pt;
    const max = (@as(u32, 1) << @intCast(bits)) - 1;
    if (pt == 0) return std.fmt.bufPrint(buf, "component {d} reconstructs to {d}, above 2^{d}-1 = {d} (T.81 H.1.2); {d} sample(s) in this scan exceed it", .{ e.id, e.value, bits, max, e.count });
    return std.fmt.bufPrint(buf, "component {d} reconstructs to {d} before the point transform (Pt={d}), above 2^{d}-1 = {d} (T.81 H.1.2); {d} sample(s) in this scan exceed it", .{ e.id, e.value, pt, bits, max, e.count });
}

/// The one finding 78 in `items`, checked against `e`; none when e.count
/// is 0.
fn expectFinding(items: []const jpegz.Finding, e: Expected, precision: u8, pt: u4) !?jpegz.Finding {
    var found: ?jpegz.Finding = null;
    for (items) |f| if (f.code == .lossless_sample_out_of_range) {
        try std.testing.expect(found == null);
        found = f;
    };
    if (e.count == 0) {
        try std.testing.expect(found == null);
        return null;
    }
    const f = found orelse return error.TestExpectedFinding78;
    var buf: [192]u8 = undefined;
    try std.testing.expectEqual(jpegz.Severity.warn, f.severity);
    try std.testing.expect(f.offset_is_exact);
    try std.testing.expectEqual(@as(?u64, e.offset), f.offset);
    try std.testing.expectEqualStrings(try expectedDetail(&buf, e, precision, pt), f.detail.?);
    return f;
}

test "finding 78 matches an independent reconstruction over every sampling layout" {
    const allocator = std.testing.allocator;
    const samplings = [_][]const [2]u8{
        &.{.{ 1, 1 }},                                     &.{.{ 2, 2 }}, // one component: one sample per MCU
        &.{ .{ 1, 1 }, .{ 1, 1 } },                        &.{ .{ 2, 1 }, .{ 1, 1 }, .{ 1, 1 } },
        &.{ .{ 2, 2 }, .{ 1, 1 }, .{ 1, 1 } },             &.{ .{ 1, 2 }, .{ 1, 1 } },
        &.{ .{ 1, 1 }, .{ 3, 1 } },                        &.{ .{ 2, 2 }, .{ 2, 1 }, .{ 1, 2 }, .{ 1, 1 } },
        &.{ .{ 1, 3 }, .{ 1, 1 }, .{ 1, 1 } },             &.{ .{ 4, 1 }, .{ 1, 1 } },
    };
    var prng = std.Random.DefaultPrng.init(0x78);
    const rand = prng.random();
    var with_finding: usize = 0;
    for (0..400) |round| {
        const precision: u8 = rand.intRangeAtMost(u8, 2, 16);
        const layout = Layout{
            .width = rand.intRangeAtMost(usize, 1, 13),
            .height = rand.intRangeAtMost(usize, 1, 9),
            .precision = precision,
            .pt = @intCast(rand.uintLessThan(u8, @min(precision - 1, 4))),
            .predictor = rand.intRangeAtMost(u8, 1, 7),
            .sampling = samplings[round % samplings.len],
            .restart_rows = rand.uintLessThan(usize, 3),
        };
        errdefer std.debug.print("round {d}: {any}\n", .{ round, layout });
        const max: u32 = (@as(u32, 1) << @intCast(precision - layout.pt)) - 1;
        // Every fourth round stays in range; the others put roughly one
        // image sample in 25 above it, and padding often.
        const odds: u32 = if (round % 4 == 0) 0 else 25;
        var targets: [4][]u16 = undefined;
        const nc = layout.sampling.len;
        var max_h: usize = 1;
        var max_v: usize = 1;
        for (layout.sampling) |s| {
            max_h = @max(max_h, s[0]);
            max_v = @max(max_v, s[1]);
        }
        for (layout.sampling, 0..) |s, c| {
            const h: usize = if (nc > 1) s[0] else 1;
            const v: usize = if (nc > 1) s[1] else 1;
            const pw = (if (nc > 1) std.math.divCeil(usize, layout.width, max_h) catch unreachable else layout.width) * h;
            const ph = (if (nc > 1) std.math.divCeil(usize, layout.height, max_v) catch unreachable else layout.height) * v;
            targets[c] = try allocator.alloc(u16, pw * ph);
            for (targets[c]) |*t| t.* = if (odds != 0 and max < 0xffff and rand.uintLessThan(u32, odds) == 0)
                rand.intRangeAtMost(u16, @intCast(max + 1), 0xffff)
            else
                @intCast(rand.intRangeAtMost(u32, 0, max));
        }
        defer for (targets[0..nc]) |t| allocator.free(t);
        const built = try build(allocator, layout, targets[0..nc]);
        defer allocator.free(built.data);
        with_finding += @intFromBool(built.expected.count > 0);

        var report = try jpegz.validate(allocator, built.data);
        defer report.deinit(allocator);
        for (report.findings.items) |f| if (f.severity == .fail) {
            std.debug.print("unexpected FAIL {t} @{?d}: {s}\n", .{ f.code, f.offset, f.detail orelse "" });
            return error.TestUnexpectedFail;
        };
        const from_validator = try expectFinding(report.findings.items, built.expected, precision, layout.pt);

        // The pixel decoder (1x1 sampling) returns the same finding and the
        // samples themselves, shifted by Pt and cut to the sample width.
        var all_1x1 = true;
        for (layout.sampling) |s| all_1x1 = all_1x1 and s[0] == 1 and s[1] == 1;
        if (!all_1x1) continue;
        var sink = jpegz.FindingsSink.init(allocator);
        defer sink.deinit();
        var image = try jpegz.decodeWithOptions(allocator, built.data, .{ .findings_sink = &sink });
        defer image.deinit(allocator);
        const from_decoder = try expectFinding(sink.items(), built.expected, precision, layout.pt);
        if (from_validator) |f| try std.testing.expectEqualStrings(f.detail.?, from_decoder.?.detail.?);
        for (0..layout.width * layout.height) |i| for (0..nc) |c| {
            const want: u16 = @truncate(@as(u32, targets[c][i]) << layout.pt);
            const got: u16 = if (precision <= 8) image.pixels[i * nc + c] else std.mem.bytesToValue(u16, image.pixels[(i * nc + c) * 2 ..][0..2]);
            try std.testing.expectEqual(if (precision <= 8) want & 0xff else want, got);
        };
    }
    // The rounds exercised both outcomes.
    try std.testing.expect(with_finding > 150 and with_finding <= 300);
}

test "finding 78 on a libjpeg-turbo stream whose frame understates its precision" {
    // Samples (37x + 101y + 53c + 7xy) mod 2^14, written at P=14 with
    // predictor 4 (LOSSLESS_COMPONENTS_PROVENANCE.md). Declared P=12, the
    // initial prediction drops from 2^13 to 2^11, so with predictor 4 every
    // sample reconstructs 6144 lower, modulo 2^16.
    const allocator = std.testing.allocator;
    const fixture = @embedFile("fixtures/lossless_8x6_2comp_p14_pred4.jpg");
    var clean = try jpegz.validate(allocator, fixture);
    defer clean.deinit(allocator);
    try std.testing.expect(try expectFinding(clean.findings.items, .{}, 14, 0) == null);

    const data = try allocator.dupe(u8, fixture);
    defer allocator.free(data);
    const sof = std.mem.indexOf(u8, data, &.{ 0xff, 0xc3 }).?;
    try std.testing.expectEqual(@as(u8, 14), data[sof + 4]);
    data[sof + 4] = 12;
    const sos = std.mem.indexOf(u8, data, &.{ 0xff, 0xda }).?;
    var e: Expected = .{ .offset = sos + 2 + ((@as(usize, data[sos + 2]) << 8) | data[sos + 3]) };
    var want: [8 * 6 * 2]u16 = undefined;
    for (0..6) |y| for (0..8) |x| for (0..2) |c| {
        const s: u32 = @intCast((37 * x + 101 * y + 53 * c + 7 * x * y) & 0x3fff);
        const v: u16 = @truncate(s -% 6144);
        want[(y * 8 + x) * 2 + c] = v;
        if (v > 4095) {
            // Sample (0, 0, 0) is 0, so the first lies in MCU 0, where
            // the entropy data starts. The component identifiers are 0, 1.
            if (e.count == 0) e = .{ .id = @intCast(c), .value = v, .offset = e.offset };
            e.count += 1;
        }
    };
    try std.testing.expect(e.count > 0);
    var report = try jpegz.validate(allocator, data);
    defer report.deinit(allocator);
    _ = try expectFinding(report.findings.items, e, 12, 0);
    try std.testing.expect(report.isValid());

    var sink = jpegz.FindingsSink.init(allocator);
    defer sink.deinit();
    var image = try jpegz.decodeWithOptions(allocator, data, .{ .findings_sink = &sink });
    defer image.deinit(allocator);
    _ = try expectFinding(sink.items(), e, 12, 0);
    try std.testing.expectEqual(want.len * 2, image.pixels.len);
    for (want, 0..) |w, i| try std.testing.expectEqual(w, std.mem.bytesToValue(u16, image.pixels[i * 2 ..][0..2]));
}
