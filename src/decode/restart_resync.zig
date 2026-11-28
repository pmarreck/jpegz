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
/// fault, if any): move `br` to the next marker when that is `expected`.
/// `zero_padding` says the check found all-zero pad bits, a known encoder
/// defect it reported as such; whole bytes after them are then the
/// boundary's fault, FAIL 8 at the first, as at a scan's end (validate,
/// 2026-11-28). `base` is the file offset of `br.data[0]`.
pub fn toExpectedRst(br: *bitstream.BitReader, base: usize, expected: u8, zero_padding: bool, sink: ?*FindingsSink) !void {
    const m = br.peekMarker() orelse return;
    if (m.byte != expected) return;
    // All-zero padding leaves at most 7 bits in the reader, so the first
    // byte after it is at byte_pos.
    if (zero_padding and m.at > br.byte_pos) if (sink) |s| {
        const n = m.at - br.byte_pos;
        var buf: [96]u8 = undefined;
        try s.emitExact(.fail, .extraneous_bytes_before_marker, base + br.byte_pos, std.fmt.bufPrint(&buf, "{d} whole {s} after zero padding before marker 0x{X:0>2}", .{ n, if (n == 1) "byte" else "bytes", m.byte }) catch buf[0..0]);
    };
    br.abandonToMarker();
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
