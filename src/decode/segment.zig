//! Shared JPEG marker-segment primitives.
//!
//! Single source of truth for the handful of byte-level helpers that
//! are genuinely decoder-independent (same on-disk encoding regardless
//! of SOF profile). Keeps baseline / progressive / lossless / JPEG-LS
//! from each carrying their own byte-identical copy.
//!
//! Scope is deliberately narrow: ONLY primitives that are provably
//! identical across decoders live here. `parseSof` / `parseDqt` /
//! `parseDht` / `parseSos` are NOT here — they have diverged per
//! decoder (error-reporting style, lossless's DC-only Huffman tables,
//! per-profile FrameInfo/ScanInfo shapes) and unifying them is a
//! separate, deliberate refactor, not a mechanical dedupe.

/// Read a 2-byte big-endian JPEG segment length (T.81 §B.1.1.4: the
/// `Lf`/`Lp`/… field that includes its own 2 bytes). Returns 0 when
/// the read would run past the buffer, so callers can treat 0 as
/// "truncated / no valid length here".
pub fn parseSegmentLength(data: []const u8, pos: usize) usize {
    if (pos + 1 >= data.len) return 0;
    return (@as(usize, data[pos]) << 8) | data[pos + 1];
}

/// The position of the next 0xFF at or after `from` that can start a marker
/// segment, for walking past extraneous bytes between segments (libjpeg's
/// "extraneous bytes before marker"). Bytes that run into an RST or a stuffed
/// 0xFF00 are the entropy data of a scan whose header was lost, so the walk
/// passes them: one damage stays one finding instead of one per restart
/// interval (found 2026-11-28). T.81 decoders only: JPEG-LS stuffs bits after
/// 0xFF differently. With no extraneous bytes, `from` itself.
pub fn skipExtraneous(data: []const u8, from: usize) usize {
    var pos = from;
    while (true) {
        while (pos < data.len and data[pos] != 0xFF) pos += 1;
        if (pos == from or pos + 1 >= data.len) return pos;
        const b = data[pos + 1];
        if (b != 0x00 and !(b >= 0xD0 and b <= 0xD7)) return pos;
        pos += 2;
    }
}

test "extraneous bytes pass the RSTs and stuffed bytes of orphaned entropy data" {
    const std = @import("std");
    // 2 junk bytes, RST0, data with a stuffed 0xFF00, RST1, data, then DHT.
    const data = [_]u8{ 0x12, 0x34, 0xFF, 0xD0, 0x56, 0xFF, 0x00, 0x78, 0xFF, 0xD1, 0x9A, 0xFF, 0xC4, 0x00 };
    try std.testing.expectEqual(@as(usize, 11), skipExtraneous(&data, 0));
    // At a marker already: no extraneous bytes, even when it is an RST.
    try std.testing.expectEqual(@as(usize, 2), skipExtraneous(&data, 2));
    // Junk that runs to a segment marker stops there.
    const plain = [_]u8{ 0x01, 0x02, 0xFF, 0xDB, 0x00 };
    try std.testing.expectEqual(@as(usize, 2), skipExtraneous(&plain, 0));
}
