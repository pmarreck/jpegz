//! Tolerant decoding at a restart boundary whose interval left data before
//! the next marker (found 2026-11-28). The decoders used to report the RST
//! missing and decode the next interval from those leftover bits, which put
//! them one RST behind the file: every later boundary then reported "expected
//! RSTn but got RSTm" for markers the file had in order, jpegz's own resync
//! error presented as the file's.
//!
//! The next marker tells the two cases apart. When it is the RST expected,
//! the leftover data belongs to this interval, and the reader moves to that
//! marker, as libjpeg does. When it is any other marker, the RST itself is
//! missing, and decoding goes on from where it is, which keeps the samples of
//! the interval that follows.

const std = @import("std");
const bitstream = @import("bitstream.zig");
const FindingsSink = @import("findings.zig").FindingsSink;

/// After the boundary check of a tolerant decode (which reported its own
/// fault, if any): move `br` to the next marker when that is `expected`, or,
/// with `expected` null (a scan's end, which any marker closes), to the next
/// marker whatever it is.
/// `zero_padding` says the check found all-zero pad bits, a known encoder
/// defect it reported as such; whole bytes after them are then the
/// boundary's fault, FAIL 8 at the first, as at a scan's end (validate,
/// 2026-11-28). `base` is the file offset of `br.data[0]`.
pub fn toExpectedRst(br: *bitstream.BitReader, base: usize, expected: ?u8, zero_padding: bool, sink: ?*FindingsSink) !void {
    const m = br.peekMarker() orelse return;
    if (expected) |e| if (m.byte != e) return;
    // All-zero padding leaves at most 7 bits in the reader, so the first
    // byte after it is at byte_pos.
    if (zero_padding and m.at > br.byte_pos) if (sink) |s| {
        const n = m.at - br.byte_pos;
        var buf: [96]u8 = undefined;
        try s.emitExact(.fail, .extraneous_bytes_before_marker, base + br.byte_pos, std.fmt.bufPrint(&buf, "{d} whole {s} after zero padding before marker 0x{X:0>2}", .{ n, if (n == 1) "byte" else "bytes", m.byte }) catch buf[0..0]);
    };
    br.abandonToMarker();
}

/// The boundary check found whole bytes after valid padding (`t`). When the
/// marker after them is `expected` (null at a scan's end: any marker), they
/// are extraneous: FAIL 8 at the first, and the reader moves to the marker,
/// as libjpeg skips them. Otherwise that RST is missing and the bytes are the
/// next interval's data: 56 where the RST belongs, and the reader rewinds to
/// them, whole bytes it had already loaded included. True when the RST is
/// missing: the caller then starts the next interval where the reader is.
pub fn trailingBytes(br: *bitstream.BitReader, base: usize, expected: ?u8, t: bitstream.BitReader.TrailingBytes, sink: ?*FindingsSink) !bool {
    var buf: [112]u8 = undefined;
    if (expected == null or t.marker == expected.?) {
        if (sink) |s| try s.emitExact(.fail, .extraneous_bytes_before_marker, base + t.first, std.fmt.bufPrint(&buf, "{d} whole {s} after valid padding before marker 0x{X:0>2}", .{ t.count, if (t.count == 1) "byte" else "bytes", t.marker }) catch buf[0..0]);
        br.byte_pos = t.marker_at;
        br.seekToMarker();
        return false;
    }
    if (sink) |s| try s.emitExact(.fail, .restart_marker_missing, base + t.first, std.fmt.bufPrint(&buf, "no marker where RST{d} belongs; the bytes that follow are read as the next interval", .{expected.? - 0xD0}) catch buf[0..0]);
    br.byte_pos = t.first;
    br.buf = 0;
    br.bits_valid = 0;
    br.marker_seen = false;
    return true;
}

/// What libjpeg's jpeg_resync_to_restart (jdmarker.c) does with an RSTm
/// found where RSTn is expected, by the distance from n to m.
pub const Resync = enum {
    /// One or two ahead: the expected interval is missing. Leave the marker
    /// for the next boundary, so this interval decodes as empty and later
    /// ones keep their positions.
    ahead,
    /// One or two behind: a stale marker. Skip to the next and decide again.
    behind,
    /// The one expected, or too far either way: discard it and go on. The
    /// count stays the decoder's own (n + 1 next), so one damaged marker
    /// byte does not make every later RST look out of sequence.
    take,
};

pub fn resync(expected: u8, found: u8) Resync {
    return switch ((found -% expected) & 7) {
        1, 2 => .ahead,
        6, 7 => .behind,
        else => .take,
    };
}

/// The decision for the wrong RST at `br` (whose marker is seen), with
/// evidence libjpeg does not use: the marker after it. libjpeg cannot tell a
/// damaged marker number from lost intervals, so an RST2 damaged to RST3
/// makes it treat the next interval as missing, then skip the file's own
/// RST3 as stale, with a good interval behind it. When the next marker
/// continues the count from the RST expected, the one found was damaged in
/// place and no interval was lost: take it. Otherwise libjpeg's rule.
pub fn decide(br: *const bitstream.BitReader, expected: u8) Resync {
    var probe = br.*;
    probe.skipPastMarker();
    if (probe.peekMarker()) |m| if (m.byte == 0xD0 + ((expected - 0xD0 + 1) & 7)) return .take;
    return resync(expected, br.marker_byte);
}

test "a damaged RST number is taken when the next marker continues the count" {
    // RST0, data, "RST3" where RST1 belongs, data, RST2.
    const damaged = [_]u8{ 0xFF, 0xD3, 0x11, 0x22, 0xFF, 0xD2, 0x00 };
    var br = bitstream.BitReader.init(&damaged);
    br.seekToMarker();
    try std.testing.expectEqual(Resync.take, decide(&br, 0xD1));
    // RST3 after RST0 with RST4 next: RST1 and RST2 were lost, so libjpeg's
    // rule (two ahead) holds.
    const lost = [_]u8{ 0xFF, 0xD3, 0x11, 0x22, 0xFF, 0xD4, 0x00 };
    var br2 = bitstream.BitReader.init(&lost);
    br2.seekToMarker();
    try std.testing.expectEqual(Resync.ahead, decide(&br2, 0xD1));
}

test "libjpeg's resync by distance" {
    try std.testing.expectEqual(Resync.take, resync(0xD2, 0xD2));
    try std.testing.expectEqual(Resync.ahead, resync(0xD2, 0xD3));
    try std.testing.expectEqual(Resync.ahead, resync(0xD7, 0xD1)); // wraps
    try std.testing.expectEqual(Resync.behind, resync(0xD2, 0xD1));
    try std.testing.expectEqual(Resync.behind, resync(0xD0, 0xD6));
    try std.testing.expectEqual(Resync.take, resync(0xD2, 0xD6)); // too far
    try std.testing.expectEqual(Resync.take, resync(0xD2, 0xD5));
}

test "leftover data moves to the expected RST; any other marker leaves the reader" {
    // One code's worth of data, then two leftover bytes, then RST1.
    const data = [_]u8{ 0x12, 0x34, 0x56, 0xFF, 0xD1, 0x00 };
    var br = bitstream.BitReader.init(&data);
    br.byte_pos = 1;
    try toExpectedRst(&br, 0, 0xD1, false, null);
    try std.testing.expect(br.marker_seen and br.marker_byte == 0xD1 and br.byte_pos == 3);
    // RST1 found where RST0 belongs: the RST is missing, so stay.
    var other = bitstream.BitReader.init(&data);
    other.byte_pos = 1;
    try toExpectedRst(&other, 0, 0xD0, false, null);
    try std.testing.expectEqual(@as(usize, 1), other.byte_pos);
    // At a scan's end any marker closes the data.
    var end = bitstream.BitReader.init(&data);
    end.byte_pos = 1;
    try toExpectedRst(&end, 0, null, false, null);
    try std.testing.expectEqual(@as(usize, 3), end.byte_pos);
}

test "whole bytes after zero padding are FAIL 8 at the first" {
    const data = [_]u8{ 0x10, 0xAB, 0xCD, 0xFF, 0xD3, 0x00 };
    var br = bitstream.BitReader.init(&data);
    br.byte_pos = 1;
    var sink = FindingsSink.init(std.testing.allocator);
    defer sink.deinit();
    try toExpectedRst(&br, 100, 0xD3, true, &sink);
    try std.testing.expectEqual(@as(usize, 1), sink.items().len);
    const f = sink.items()[0];
    try std.testing.expectEqual(@as(?u64, 101), f.offset);
    try std.testing.expect(f.offset_is_exact);
    try std.testing.expectEqualStrings("2 whole bytes after zero padding before marker 0xD3", f.detail.?);
}
