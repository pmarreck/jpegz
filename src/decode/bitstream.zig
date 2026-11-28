//! JPEG entropy-coded bitstream reader.
//!
//! Inside an SOS scan, the byte sequence `0xFF 0x00` is a literal
//! `0xFF` payload byte (T.81 §F.1.2.3 byte stuffing). Any other
//! `0xFF NN` is a marker — those terminate the scan. This reader
//! consumes raw bytes from the entropy stream and produces an
//! MSB-first bit stream, transparently handling the FF/00 stuffing.
//!
//! The reader tracks "marker reached" state separately from "stream
//! exhausted" — an upstream MCU loop checks `markerHit()` after each
//! coefficient block to know whether to stop and let the marker
//! parser take over (RST handling, EOI, next SOS, etc.).
//!
//! Hot path: peek 16 bits at a time so the Huffman fast-lookup table
//! can inspect them without per-bit overhead. `consume(N)` advances
//! the bit cursor.

const std = @import("std");

/// Returned by `peek` when the stream has been fully consumed AND
/// no marker was found. Distinct from `markerHit()` (which means
/// a marker terminated the scan cleanly).
pub const Error = error{
    UnexpectedEnd,
    /// Caller asked for more bits than the reader can provide
    /// (stream exhausted with no marker; usually means truncated input).
    NotEnoughBits,
};

pub const BitReader = struct {
    data: []const u8,
    /// Byte position in `data`.
    byte_pos: usize,
    /// Bit-buffer accumulator (top bits-valid bits are payload, MSB-first).
    /// Up to 32 bits of lookahead so peek16() always returns a full
    /// 16 even after a refill.
    buf: u32,
    /// Number of valid payload bits currently in `buf`.
    bits_valid: u5,
    /// Set true when the scan was terminated by a marker (other than
    /// 0xFF 0x00 byte-stuffing). The marker byte that triggered exit
    /// is captured in `marker_byte` for the caller's marker dispatcher.
    marker_seen: bool,
    marker_byte: u8,

    pub fn init(data: []const u8) BitReader {
        return .{
            .data = data,
            .byte_pos = 0,
            .buf = 0,
            .bits_valid = 0,
            .marker_seen = false,
            .marker_byte = 0,
        };
    }

    /// Pull bytes from `data` into the bit buffer until at least
    /// `min_bits` valid bits are available, OR a marker is reached,
    /// OR the stream is exhausted. Handles 0xFF 0x00 stuffing.
    fn refill(self: *BitReader, min_bits: u5) void {
        while (self.bits_valid < min_bits and !self.marker_seen) {
            if (self.byte_pos >= self.data.len) return;
            const b = self.data[self.byte_pos];
            self.byte_pos += 1;
            if (b == 0xFF) {
                // Byte stuffing or marker. Need next byte to know.
                if (self.byte_pos >= self.data.len) {
                    // Dangling 0xFF at EOF: treat as marker-with-undefined-byte.
                    self.marker_seen = true;
                    self.marker_byte = 0;
                    return;
                }
                const next = self.data[self.byte_pos];
                self.byte_pos += 1;
                if (next == 0x00) {
                    // Stuffed literal 0xFF — push it as a payload byte.
                    self.buf |= (@as(u32, 0xFF) << @intCast(24 - self.bits_valid));
                    self.bits_valid += 8;
                } else {
                    // Real marker. Step the byte position back so the
                    // marker parser sees the 0xFF 0xNN pair.
                    self.byte_pos -= 2;
                    self.marker_seen = true;
                    self.marker_byte = next;
                    return;
                }
            } else {
                self.buf |= (@as(u32, b) << @intCast(24 - self.bits_valid));
                self.bits_valid += 8;
            }
        }
    }

    /// Look at the next `n` bits without consuming. n in 1..16.
    /// Returns 0-extended if fewer bits are available.
    pub fn peekBits(self: *BitReader, n: u5) u16 {
        std.debug.assert(n >= 1 and n <= 16);
        if (self.bits_valid < n) self.refill(n);
        // Top n bits of buf, right-aligned.
        return @intCast((self.buf >> @intCast(32 - @as(u6, n))) & ((@as(u32, 1) << n) - 1));
    }

    /// Consume `n` bits previously inspected via peekBits.
    pub fn consume(self: *BitReader, n: u5) void {
        std.debug.assert(n <= self.bits_valid);
        self.buf <<= @intCast(n);
        self.bits_valid -= n;
    }

    /// Read and consume `n` bits. Returns NotEnoughBits if a marker
    /// was hit before n bits could be assembled.
    pub fn readBits(self: *BitReader, n: u5) Error!u16 {
        std.debug.assert(n >= 1 and n <= 16);
        if (self.bits_valid < n) self.refill(n);
        if (self.bits_valid < n) return error.NotEnoughBits;
        const v = self.peekBits(n);
        self.consume(n);
        return v;
    }

    /// True if a non-stuffing marker terminated the entropy stream.
    pub fn markerHit(self: BitReader) bool {
        return self.marker_seen;
    }

    /// Byte offset of the 0xFF that started the terminating marker.
    /// Only valid after `markerHit() == true`.
    pub fn markerOffset(self: BitReader) usize {
        return self.byte_pos;
    }

    /// Reposition the reader just past a marker we've already seen
    /// (sets byte_pos forward by 2 to skip the FF Mm pair, clears the
    /// bit buffer, and resets marker_seen so subsequent reads can hit
    /// the next marker). Used by JPEG decoders to handle restart
    /// markers (RSTm) inline without re-creating the BitReader,
    /// which would lose absolute-offset tracking when the original
    /// data slice was sub-sliced earlier.
    pub fn skipPastMarker(self: *BitReader) void {
        std.debug.assert(self.marker_seen);
        self.byte_pos += 2;
        self.buf = 0;
        self.bits_valid = 0;
        self.marker_seen = false;
        self.marker_byte = 0;
    }

    /// Finish a Huffman-coded scan or restart segment without discarding
    /// unchecked entropy. T.81 F.1.2.3 permits at most seven all-one pad bits.
    /// Lookahead bytes count as payload; FF marker fill does not.
    /// `PaddingZeroBits` means one to seven leftover bits that are all 0, the
    /// pattern some encoders write; `PaddingNotOnes` means a mix of 0s and 1s.
    /// `padByteOffset` and `padBitCount` then describe them, until the reader
    /// moves. `InvalidEntropyBoundary` means a whole extra byte of entropy or
    /// no marker at the boundary.
    pub fn finishHuffmanSegment(self: *BitReader) error{ InvalidEntropyBoundary, PaddingNotOnes, PaddingZeroBits }!u8 {
        if (self.bits_valid > 7) return error.InvalidEntropyBoundary;
        if (self.bits_valid != 0) {
            const mask = @as(u32, std.math.maxInt(u32)) << @intCast(32 - @as(u6, self.bits_valid));
            if (self.buf & mask == 0) return error.PaddingZeroBits;
            if (self.buf & mask != mask) return error.PaddingNotOnes;
        }
        self.seekToMarker();
        if (!self.marker_seen) return error.InvalidEntropyBoundary;
        return self.marker_byte;
    }

    /// `first` is the offset in `data` of the first whole byte, `marker_at`
    /// that of the marker's 0xFF.
    pub const TrailingBytes = struct { count: usize, marker: u8, first: usize, marker_at: usize };

    /// A position snapshot, cheap enough to take before every code, so a
    /// fault can name the byte holding the code's first bit (`markOffset`).
    pub const Mark = struct { byte_pos: usize, bits_valid: u5 };

    pub fn mark(self: *const BitReader) Mark {
        return .{ .byte_pos = self.byte_pos, .bits_valid = self.bits_valid };
    }

    /// Offset in `data` of the byte that held the first unconsumed bit at `m`.
    pub fn markOffset(self: *const BitReader, m: Mark) usize {
        return self.walkBack(m.byte_pos, (@as(usize, m.bits_valid) + 7) / 8);
    }

    /// Step back over `payload_bytes` buffered payload bytes ending before
    /// `from`; a stuffed 0xFF 0x00 is one payload byte.
    fn walkBack(self: *const BitReader, from: usize, payload_bytes: usize) usize {
        var pos = from;
        var n = payload_bytes;
        while (n > 0 and pos > 0) : (n -= 1) {
            pos -= 1;
            if (pos > 0 and self.data[pos] == 0x00 and self.data[pos - 1] == 0xFF) pos -= 1;
        }
        return pos;
    }

    /// After `finishHuffmanSegment` reports `InvalidEntropyBoundary`: when the
    /// current byte's remaining pad bits are all 1 and only whole payload
    /// bytes stand between them and a marker, the number of those bytes (a
    /// stuffed 0xFF00 counts once; 0xFF fill before the marker counts none)
    /// and the marker. This is libjpeg's "extraneous bytes before marker"
    /// case, told apart from invalid entropy. Read-only; null otherwise.
    pub fn trailingBytesAfterPadding(self: *const BitReader) ?TrailingBytes {
        const partial: u5 = self.bits_valid % 8;
        if (partial != 0) {
            const pad = self.buf >> @intCast(32 - @as(u6, partial));
            if (pad != (@as(u32, 1) << partial) - 1) return null;
        }
        var count: usize = self.bits_valid / 8;
        var first: ?usize = if (count > 0) self.walkBack(self.byte_pos, count) else null;
        var pos = self.byte_pos;
        while (pos < self.data.len) {
            if (self.data[pos] != 0xFF) {
                if (first == null) first = pos;
                count += 1;
                pos += 1;
                continue;
            }
            if (pos + 1 >= self.data.len) return null;
            switch (self.data[pos + 1]) {
                0x00 => {
                    if (first == null) first = pos;
                    count += 1;
                    pos += 2;
                },
                0xFF => pos += 1,
                else => |marker| return if (count > 0) .{ .count = count, .marker = marker, .first = first.?, .marker_at = pos } else null,
            }
        }
        return null;
    }

    /// Byte offset in `data` of the leftover pad bits after `PaddingNotOnes`.
    /// Bytes enter the buffer whole, so fewer than eight leftover bits are the
    /// low bits of the latest payload byte, and refill parks `byte_pos` on a
    /// marker rather than past it. A stuffed FF payload byte has only 1 bits,
    /// so it can never be the byte reported here.
    pub fn padByteOffset(self: BitReader) usize {
        std.debug.assert(self.bits_valid != 0 and self.byte_pos != 0);
        return self.byte_pos - 1;
    }

    /// Number of leftover pad bits after a padding error.
    pub fn padBitCount(self: BitReader) u8 {
        std.debug.assert(self.bits_valid != 0 and self.bits_valid < 8);
        return @intCast(self.bits_valid);
    }

    /// Discard any padding bits in the bit buffer (per T.81 §F.1.2.3
    /// the encoder pads to byte boundary with 1-bits before emitting
    /// a restart marker), then peek at the next bytes in `data` to
    /// detect a marker. Used by JPEG decoders at MCU restart-interval
    /// boundaries: the previous MCU's last AC coefficient was decoded
    /// successfully and the bit buffer may still have unconsumed
    /// padding bits, so `marker_seen` hasn't fired via `refill()`. This
    /// method ensures the BitReader's marker_seen / marker_byte state
    /// reflects what's actually at byte_pos.
    /// After a fault in the entropy data: drop the buffered bits and move to
    /// the next marker (0xFF followed by a byte other than 0x00 or 0xFF), the
    /// next point where decoding can resynchronize.
    /// The next marker at or after the read position (0xFF, then a byte
    /// other than 0x00 or 0xFF), without moving: its offset and byte.
    pub fn peekMarker(self: *const BitReader) ?struct { at: usize, byte: u8 } {
        var i = self.byte_pos;
        while (i + 1 < self.data.len and !(self.data[i] == 0xFF and self.data[i + 1] != 0x00 and self.data[i + 1] != 0xFF)) i += 1;
        if (i + 1 >= self.data.len) return null;
        return .{ .at = i, .byte = self.data[i + 1] };
    }

    pub fn abandonToMarker(self: *BitReader) void {
        var i = self.byte_pos;
        while (i + 1 < self.data.len and !(self.data[i] == 0xFF and self.data[i + 1] != 0x00 and self.data[i + 1] != 0xFF)) i += 1;
        self.byte_pos = @min(i, self.data.len);
        self.seekToMarker();
    }

    /// Stop reading the scan: drop the buffered bits and move to the next
    /// marker that is not an RST, where the scan's entropy data ends.
    pub fn skipToScanEnd(self: *BitReader) void {
        var i = self.byte_pos;
        while (i + 1 < self.data.len and !(self.data[i] == 0xFF and self.data[i + 1] != 0x00 and self.data[i + 1] != 0xFF and (self.data[i + 1] < 0xD0 or self.data[i + 1] > 0xD7))) i += 1;
        self.byte_pos = @min(i, self.data.len);
        self.seekToMarker();
    }

    pub fn seekToMarker(self: *BitReader) void {
        // Drop padding bits — at restart boundaries these are 1-bits
        // the encoder added to reach byte alignment before the marker.
        self.buf = 0;
        self.bits_valid = 0;
        // Advance past any leading 0xFF fill bytes (rare but legal).
        while (self.byte_pos < self.data.len and self.data[self.byte_pos] == 0xFF and
            self.byte_pos + 1 < self.data.len and self.data[self.byte_pos + 1] == 0xFF)
        {
            self.byte_pos += 1;
        }
        if (self.byte_pos + 1 >= self.data.len) {
            self.marker_seen = false;
            return;
        }
        if (self.data[self.byte_pos] == 0xFF and self.data[self.byte_pos + 1] != 0x00) {
            self.marker_seen = true;
            self.marker_byte = self.data[self.byte_pos + 1];
        } else {
            self.marker_seen = false;
        }
    }
};

// ── Tests ────────────────────────────────────────────────────

test "Huffman boundary accepts only all-one partial-byte padding with or without lookahead" {
    // T.81 F.1.2.3. Start with legal stuffed FF; flip each padding bit
    // individually while preserving all consumed bits. No Huffman encoder.
    for (0..8) |padding| {
        for ([_]bool{ false, true }) |lookahead| {
            var good = BitReader.init(&.{ 0xff, 0x00, 0xff, 0xd9 });
            _ = try good.readBits(@intCast(8 - padding));
            if (lookahead) _ = good.peekBits(16);
            try std.testing.expectEqual(@as(u8, 0xd9), try good.finishHuffmanSegment());
            try std.testing.expectEqual(@as(usize, 2), good.byte_pos);
            for (0..padding) |bit| {
                const changed: u8 = 0xff ^ (@as(u8, 1) << @intCast(bit));
                var bad = BitReader.init(&.{ changed, 0xff, 0xd9 });
                _ = try bad.readBits(@intCast(8 - padding));
                if (lookahead) _ = bad.peekBits(16);
                // A lone pad bit that is not 1 is all zeros.
                const expected = if (padding == 1) error.PaddingZeroBits else error.PaddingNotOnes;
                try std.testing.expectError(expected, bad.finishHuffmanSegment());
                try std.testing.expectEqual(@as(usize, 0), bad.padByteOffset());
            }
        }
    }
}

test "Huffman boundary names all-zero padding apart from mixed padding" {
    // T.81 F.1.2.3. Some encoders pad with 0 bits; damage leaves a mix. The
    // consumed bits are all 1, so only the pad bits decide the outcome.
    for (1..8) |padding| {
        const consumed: u8 = @truncate(@as(u16, 0xff00) >> @intCast(8 - padding));
        var zero = BitReader.init(&.{ consumed, 0xff, 0xd9 });
        _ = try zero.readBits(@intCast(8 - padding));
        try std.testing.expectError(error.PaddingZeroBits, zero.finishHuffmanSegment());
        try std.testing.expectEqual(@as(u8, @intCast(padding)), zero.padBitCount());
        try std.testing.expectEqual(@as(usize, 0), zero.padByteOffset());
    }
}

test "Huffman boundary distinguishes marker fill from whole extra entropy bytes" {
    const cases = [_]struct { data: []const u8, valid: bool }{
        .{ .data = &.{ 0xaf, 0xff, 0xd9 }, .valid = true },
        .{ .data = &.{ 0xaf, 0xff, 0xff, 0xd9 }, .valid = true },
        .{ .data = &.{ 0xaf, 0xff, 0xff, 0xff, 0xd0 }, .valid = true },
        .{ .data = &.{ 0xaf, 0x00, 0xff, 0xd9 }, .valid = false },
        .{ .data = &.{ 0xaf, 0xff, 0x00, 0xff, 0xd9 }, .valid = false },
        .{ .data = &.{ 0xaf, 0xff, 0xff, 0x00, 0xff, 0xd9 }, .valid = false },
        .{ .data = &.{0xaf}, .valid = false },
        .{ .data = &.{ 0xaf, 0xff }, .valid = false },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |lookahead| {
            var reader = BitReader.init(case.data);
            _ = try reader.readBits(4);
            if (lookahead) _ = reader.peekBits(16);
            if (case.valid) {
                try std.testing.expectEqual(case.data[case.data.len - 1], try reader.finishHuffmanSegment());
                try std.testing.expectEqual(case.data.len - 2, reader.byte_pos);
            } else try std.testing.expectError(error.InvalidEntropyBoundary, reader.finishHuffmanSegment());
        }
    }
}

test "BitReader basic MSB-first" {
    // 0b10110100 0b11001010 → bits MSB first: 1,0,1,1,0,1,0,0,1,1,0,0,1,0,1,0
    const data = [_]u8{ 0b10110100, 0b11001010 };
    var r = BitReader.init(&data);
    try std.testing.expectEqual(@as(u16, 1), try r.readBits(1));
    try std.testing.expectEqual(@as(u16, 0), try r.readBits(1));
    try std.testing.expectEqual(@as(u16, 1), try r.readBits(1));
    try std.testing.expectEqual(@as(u16, 1), try r.readBits(1));
    try std.testing.expectEqual(@as(u16, 0b0100), try r.readBits(4));
    try std.testing.expectEqual(@as(u16, 0b11001010), try r.readBits(8));
}

test "BitReader 0xFF 0x00 byte stuffing yields literal 0xFF byte" {
    // 0xAA 0xFF 0x00 0xBB → stream sees 0xAA 0xFF 0xBB
    const data = [_]u8{ 0xAA, 0xFF, 0x00, 0xBB };
    var r = BitReader.init(&data);
    try std.testing.expectEqual(@as(u16, 0xAA), try r.readBits(8));
    try std.testing.expectEqual(@as(u16, 0xFF), try r.readBits(8));
    try std.testing.expectEqual(@as(u16, 0xBB), try r.readBits(8));
    try std.testing.expect(!r.markerHit());
}

test "BitReader stops on real marker (FF D9 = EOI)" {
    // 0x12 0xFF 0xD9 → reads 0x12, then marker hit (D9)
    const data = [_]u8{ 0x12, 0xFF, 0xD9 };
    var r = BitReader.init(&data);
    try std.testing.expectEqual(@as(u16, 0x12), try r.readBits(8));
    // Asking for more bits returns NotEnoughBits because the marker
    // terminated the scan; bit buffer is now empty.
    try std.testing.expectError(error.NotEnoughBits, r.readBits(1));
    try std.testing.expect(r.markerHit());
    try std.testing.expectEqual(@as(u8, 0xD9), r.marker_byte);
}

test "BitReader RST marker (FF D0) terminates scan; caller decides resume" {
    const data = [_]u8{ 0x55, 0xFF, 0xD0 };
    var r = BitReader.init(&data);
    try std.testing.expectEqual(@as(u16, 0x55), try r.readBits(8));
    try std.testing.expectError(error.NotEnoughBits, r.readBits(1));
    try std.testing.expect(r.markerHit());
    try std.testing.expectEqual(@as(u8, 0xD0), r.marker_byte);
}

test "BitReader exhaustion without marker" {
    const data = [_]u8{0x12};
    var r = BitReader.init(&data);
    _ = try r.readBits(8);
    try std.testing.expectError(error.NotEnoughBits, r.readBits(1));
    // No marker — just plain end of input.
    try std.testing.expect(!r.markerHit());
}

test "BitReader 16-bit peek across stuffing boundary" {
    // 0xFF 0x00 0xFF 0x00 → stream is 0xFF 0xFF
    const data = [_]u8{ 0xFF, 0x00, 0xFF, 0x00 };
    var r = BitReader.init(&data);
    try std.testing.expectEqual(@as(u16, 0xFFFF), r.peekBits(16));
    r.consume(16);
}
