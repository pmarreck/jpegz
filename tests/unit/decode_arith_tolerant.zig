//! Tolerant arithmetic decoding (owner, 2026-11-28: "yes, we want tolerant
//! decoding to keep going"). A fault inside a restart interval (a magnitude
//! past the precision's limit, or an AC run past the band) abandons the rest
//! of that interval, and decoding resumes after the next RST, where T.81
//! re-initializes the coder, its statistics and the DC predictors. Strict
//! decoding still fails. Each test finds a one-byte damage inside interval 5
//! that makes the coder fault, deterministically, then checks the picture
//! outside the damaged block against the clean decode.

const std = @import("std");
const jpegz = @import("jpegz");
const h1 = @import("decode_helpers_1.zig");

/// Offsets of the RST markers in `data[from..to]`, at most `out.len`.
fn rsts(data: []const u8, from: usize, to: usize, out: []usize) []usize {
    var n: usize = 0;
    var i = from;
    while (i + 1 < to and n < out.len) : (i += 1) {
        if (data[i] == 0xff and data[i + 1] >= 0xd0 and data[i + 1] <= 0xd7) {
            out[n] = i;
            n += 1;
        }
    }
    return out[0..n];
}

fn isFault(f: jpegz.Finding) bool {
    return f.code == .dct_coefficient_overflow or f.code == .entropy_decode_invalid;
}

const Found = struct { data: []u8, findings: jpegz.FindingsSink, image: jpegz.Image };

/// The first one-byte change in `data[lo..hi]` (XOR 1..255, never making a
/// 0xFF) after which a lenient decode reports exactly one FAIL, a coder
/// fault at `fault_at`.
fn findFault(allocator: std.mem.Allocator, data: []const u8, lo: usize, hi: usize, fault_at: usize) !Found {
    for (lo..hi) |at| for (1..256) |x| {
        const damaged = try allocator.dupe(u8, data);
        damaged[at] ^= @intCast(x);
        if (damaged[at] == 0xff or (at > 0 and damaged[at - 1] == 0xff)) {
            allocator.free(damaged);
            continue;
        }
        var sink = jpegz.FindingsSink.init(allocator);
        const image = jpegz.decodeWithOptions(allocator, damaged, .{ .lenient = true, .findings_sink = &sink }) catch {
            sink.deinit();
            allocator.free(damaged);
            continue;
        };
        var fails: usize = 0;
        var faults: usize = 0;
        for (sink.items()) |f| if (f.severity == .fail) {
            fails += 1;
            faults += @intFromBool(isFault(f) and f.offset == fault_at);
        };
        if (fails == 1 and faults == 1) return .{ .data = damaged, .findings = sink, .image = image };
        var img = image;
        img.deinit(allocator);
        sink.deinit();
        allocator.free(damaged);
    };
    return error.TestNoFaultingDamageFound;
}

/// Every pixel outside the 8x8 block at (`bx`, `by`) matches.
fn expectSameOutsideBlock(clean: jpegz.Image, got: jpegz.Image, bx: usize, by: usize) !void {
    try std.testing.expectEqual(clean.width, got.width);
    try std.testing.expectEqual(clean.height, got.height);
    try std.testing.expectEqual(clean.pixels.len, got.pixels.len);
    const channels = clean.pixels.len / (@as(usize, clean.width) * clean.height);
    var differ_inside: usize = 0;
    for (0..clean.height) |y| for (0..clean.width) |x| {
        const inside = x / 8 == bx and y / 8 == by;
        for (0..channels) |c| {
            const i = (y * clean.width + x) * channels + c;
            if (inside) {
                differ_inside += @intFromBool(clean.pixels[i] != got.pixels[i]);
            } else if (clean.pixels[i] != got.pixels[i]) {
                std.debug.print("pixel ({d},{d}) channel {d} differs outside block ({d},{d})\n", .{ x, y, c, bx, by });
                return error.TestPixelsDifferOutsideTheDamagedBlock;
            }
        }
    };
    // The damaged block itself did change: the test exercises the fault.
    try std.testing.expect(differ_inside > 0);
}

test "a tolerant sequential arithmetic decode abandons a faulting interval and resumes at the next RST" {
    // 32x32 gray, one block per interval: 16 intervals, 15 RSTs. Interval 5
    // (between RST4 and RST5) is block (1, 1).
    const allocator = std.testing.allocator;
    const gray = h1.fixture_arith_restart_gray;
    var buf: [16]usize = undefined;
    const r = rsts(gray, 0, gray.len, &buf);
    try std.testing.expectEqual(@as(usize, 15), r.len);
    var clean = try jpegz.decode(allocator, gray);
    defer clean.deinit(allocator);
    var found = try findFault(allocator, gray, r[4] + 2, r[5], r[4] + 2);
    defer allocator.free(found.data);
    defer found.findings.deinit();
    defer found.image.deinit(allocator);
    if (jpegz.decode(allocator, found.data)) |img| {
        var i = img;
        i.deinit(allocator);
        return error.TestExpectedStrictFailure;
    } else |_| {}
    try expectSameOutsideBlock(clean, found.image, 1, 1);
}

test "a tolerant progressive arithmetic decode abandons a faulting interval and resumes at the next RST" {
    // 32x32 4:2:0 progressive: the first luma AC scan codes 16 one-block
    // intervals. Interval 5 of that scan is luma block (1, 1); chroma is
    // untouched, so every pixel outside that block matches.
    const allocator = std.testing.allocator;
    const prog = h1.fixture_arith_restart_rgb420_progressive;
    // The first SOS with one component, Cs = 1 (luma), and Ss > 0.
    var sos: usize = 0;
    var i: usize = 2;
    while (i + 9 < prog.len) : (i += 1) {
        if (prog[i] == 0xff and prog[i + 1] == 0xda and prog[i + 4] == 1 and prog[i + 5] == 1 and prog[i + 7] > 0) {
            sos = i;
            break;
        }
    }
    try std.testing.expect(sos != 0);
    const data_start = sos + 2 + ((@as(usize, prog[sos + 2]) << 8) | prog[sos + 3]);
    // The scan's data runs to the first marker that is not an RST.
    var data_end = data_start;
    while (!(prog[data_end] == 0xff and prog[data_end + 1] != 0 and (prog[data_end + 1] < 0xd0 or prog[data_end + 1] > 0xd7))) data_end += 1;
    var buf: [16]usize = undefined;
    const r = rsts(prog, data_start, data_end, &buf);
    try std.testing.expectEqual(@as(usize, 15), r.len);
    var clean = try jpegz.decode(allocator, prog);
    defer clean.deinit(allocator);
    var found = try findFault(allocator, prog, r[4] + 2, r[5], r[4] + 2);
    defer allocator.free(found.data);
    defer found.findings.deinit();
    defer found.image.deinit(allocator);
    if (jpegz.decode(allocator, found.data)) |img| {
        var im = img;
        im.deinit(allocator);
        return error.TestExpectedStrictFailure;
    } else |_| {}
    try expectSameOutsideBlock(clean, found.image, 1, 1);
}
