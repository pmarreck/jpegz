//! Repair search for a damaged Huffman table (owner, 2026-11-28: "Add a
//! test that damages a DC table too so that the parser can distinguish
//! which. Be smart."). Which table is damaged cannot be read off where the
//! faults surface: a wrong code puts the decoder out of step, and the fault
//! often appears later, while another table is read. So the hypothesis is
//! tested instead. The entries a failing interval reads before its fault
//! are the only ones its damage can be in; for each, each plausible other
//! symbol (and each swap of two of them) is tried, and an edit counts when
//! every sampled failing interval then decodes cleanly to its restart
//! marker while the sampled good ones still do. One such edit names the
//! table, the byte and the value: evidence a reader can check, not a guess.
//!
//! The decode here is syntax only (codes, amplitude bits, run bounds,
//! padding), mirroring the decoders' rules; it never touches pixels.

const std = @import("std");
const bitstream = @import("bitstream.zig");

pub const Class = enum(u1) { dc, ac };

/// A Huffman table a scan uses.
pub const Table = struct { class: Class, id: u2 };

pub const Kind = enum {
    /// Sequential: each block codes DC then AC.
    sequential,
    /// Progressive DC first scan: one DC code per block.
    dc_first,
    /// Progressive AC first scan over Ss..Se, with EOB runs.
    ac_first,
    /// Lossless (T.81 H.1.2.2): one DC-class difference code per sample;
    /// category 16 has no extra bits.
    lossless,
};

/// What one restart interval of a scan codes.
pub const Layout = struct {
    kind: Kind,
    /// The blocks of one MCU, in order, and the tables each reads.
    blocks: [10]struct { dc: u2 = 0, ac: u2 = 0 } = undefined,
    n_blocks: usize,
    /// MCUs per restart interval.
    mcus: usize,
    ss: u8 = 0,
    se: u8 = 63,
    precision: u8,
};

pub const Edit = union(enum) {
    set: struct { at: usize, index: usize, from: u8, to: u8 },
    swap: struct { at: [2]usize, index: [2]usize, value: [2]u8 },
};

pub const Repair = struct {
    table: Table,
    /// The first edit found that passes.
    edit: Edit,
    /// For a set edit, every value that passes at the same byte (sorted).
    values: [16]u8 = undefined,
    n_values: usize = 0,
    /// Passing edits at other bytes (or other swaps).
    elsewhere: usize = 0,
    /// Failures among the latest intervals that called for the search.
    recent_failed: usize,
    /// Failing intervals every passing edit decodes cleanly, and the good
    /// intervals it keeps clean.
    sampled: usize,
    kept: usize,
};

/// The bytes of the latest definition of `t` before `before` (its Tc/Th
/// byte through its last symbol), found by walking the markers from SOI.
pub fn tableRange(data: []const u8, before: usize, t: Table) ?[2]usize {
    var found: ?[2]usize = null;
    var pos: usize = 2;
    while (pos + 4 <= data.len and pos < before) {
        if (data[pos] != 0xFF) return found;
        const marker = data[pos + 1];
        if (marker == 0xFF) {
            pos += 1;
            continue;
        }
        if (marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
            pos += 2;
            continue;
        }
        if (marker == 0xD9) return found;
        const len = (@as(usize, data[pos + 2]) << 8) | data[pos + 3];
        if (len < 2 or pos + 2 + len > data.len) return found;
        const body_end = pos + 2 + len;
        if (marker == 0xC4) {
            var q = pos + 4;
            while (q + 17 <= body_end) {
                var total: usize = 0;
                for (data[q + 1 .. q + 17]) |n| total += n;
                if (q + 17 + total > body_end) break;
                if (data[q] >> 4 == @intFromEnum(t.class) and data[q] & 0x0F == t.id) found = .{ q, q + 16 + total };
                q += 17 + total;
            }
        }
        pos = body_end;
        if (marker == 0xDA) pos = segmentEnd(data, pos);
    }
    return found;
}

/// The next marker at or after `from` (0xFF then a byte other than 0x00
/// or 0xFF; an RST counts), where entropy data ends.
fn markerAt(data: []const u8, from: usize) usize {
    var i = from;
    while (i + 1 < data.len and !(data[i] == 0xFF and data[i + 1] != 0x00 and data[i + 1] != 0xFF)) i += 1;
    return i;
}

/// The next marker that is not an RST: where a scan's entropy data ends.
fn segmentEnd(data: []const u8, from: usize) usize {
    var i = markerAt(data, from);
    while (i + 1 < data.len and data[i + 1] >= 0xD0 and data[i + 1] <= 0xD7) i = markerAt(data, i + 2);
    return i;
}

/// A canonical Huffman code (T.81 C.2) whose symbols can be edited.
const Codebook = struct {
    counts: [16]u8 = .{0} ** 16,
    symbols: [256]u8 = .{0} ** 256,
    total: usize = 0,
    first: [17]i32 = .{0} ** 17,
    offset: [17]usize = .{0} ** 17,
    /// File offset of `symbols[0]`.
    sym_at: usize = 0,
    loaded: bool = false,

    fn load(data: []const u8, r: [2]usize) Codebook {
        var b: Codebook = .{ .loaded = true, .sym_at = r[0] + 17, .total = r[1] - r[0] - 16 };
        @memcpy(&b.counts, data[r[0] + 1 .. r[0] + 17]);
        @memcpy(b.symbols[0..b.total], data[r[0] + 17 .. r[1] + 1]);
        var code: i32 = 0;
        var index: usize = 0;
        for (1..17) |len| {
            b.first[len] = code;
            b.offset[len] = index;
            code = (code + b.counts[len - 1]) << 1;
            index += b.counts[len - 1];
        }
        return b;
    }

    /// The index of the next code's symbol, or null when no code matches
    /// or the data runs out.
    fn decode(self: *const Codebook, br: *bitstream.BitReader) ?usize {
        var code: i32 = 0;
        for (1..17) |len| {
            const bit = br.readBits(1) catch return null;
            code = (code << 1) | @as(i32, bit);
            const n: i32 = self.counts[len - 1];
            if (code >= self.first[len] and code < self.first[len] + n) return self.offset[len] + @as(usize, @intCast(code - self.first[len]));
        }
        return null;
    }
};

const Books = [2][4]Codebook;

/// The entries a decode read, in first-read order.
const Recorder = struct {
    seen: [2][4][256]bool = .{.{.{false} ** 256} ** 4} ** 2,
    list: [512]struct { class: Class, id: u2, index: u8 } = undefined,
    n: usize = 0,

    fn add(self: *Recorder, class: Class, id: u2, index: usize) void {
        const s = &self.seen[@intFromEnum(class)][id][index];
        if (s.* or self.n == self.list.len) return;
        s.* = true;
        self.list[self.n] = .{ .class = class, .id = id, .index = @intCast(index) };
        self.n += 1;
    }
};

fn read(book: *const Codebook, class: Class, id: u2, br: *bitstream.BitReader, rec: ?*Recorder) ?u8 {
    const i = book.decode(br) orelse return null;
    if (rec) |r| r.add(class, id, i);
    if (i >= book.total) return null;
    return book.symbols[i];
}

fn bits(br: *bitstream.BitReader, n: u8) bool {
    if (n == 0) return true;
    _ = br.readBits(@intCast(n)) catch return false;
    return true;
}

/// True when the interval at `start` decodes cleanly with `books`: every
/// code matches, every run stays in its band, and the entropy data ends in
/// all-1 padding at the marker that closes the interval.
fn clean(data: []const u8, start: usize, layout: *const Layout, books: *const Books, rec: ?*Recorder) bool {
    if (start >= data.len) return false;
    const end = markerAt(data, start);
    var br = bitstream.BitReader.init(data[start..]);
    const p = layout.precision;
    var eobrun: u32 = 0;
    for (0..layout.mcus) |_| for (layout.blocks[0..layout.n_blocks]) |blk| {
        switch (layout.kind) {
            .sequential, .dc_first => {
                const s = read(&books[0][blk.dc], .dc, blk.dc, &br, rec) orelse return false;
                if (s > p + 3 or !bits(&br, s)) return false;
                if (layout.kind == .dc_first) continue;
                var k: u16 = 1;
                while (k < 64) {
                    const rs = read(&books[1][blk.ac], .ac, blk.ac, &br, rec) orelse return false;
                    if (rs == 0x00) break;
                    if (rs == 0xF0) {
                        k += 16;
                        if (k > 64) return false;
                        continue;
                    }
                    const size = rs & 0x0F;
                    if (size == 0 or size > p + 2) return false;
                    k += rs >> 4;
                    if (k > 63 or !bits(&br, size)) return false;
                    k += 1;
                }
            },
            .lossless => {
                const s = read(&books[0][blk.dc], .dc, blk.dc, &br, rec) orelse return false;
                if (s > 16 or (s < 16 and !bits(&br, s))) return false;
            },
            .ac_first => {
                if (eobrun > 0) {
                    eobrun -= 1;
                    continue;
                }
                var k: u16 = layout.ss;
                while (k <= layout.se) {
                    const rs = read(&books[1][blk.ac], .ac, blk.ac, &br, rec) orelse return false;
                    const run = rs >> 4;
                    const size = rs & 0x0F;
                    if (size > p + 2) return false;
                    if (size == 0) {
                        if (run == 15) {
                            if (k + 15 > layout.se) return false;
                            k += 16;
                            continue;
                        }
                        eobrun = @as(u32, 1) << @intCast(run);
                        if (run > 0) eobrun += br.readBits(@intCast(run)) catch return false;
                        eobrun -= 1;
                        break;
                    }
                    k += run;
                    if (k > layout.se or !bits(&br, size)) return false;
                    k += 1;
                }
            },
        }
    };
    if (eobrun != 0) return false;
    _ = br.finishHuffmanSegment() catch |err| {
        if (err != error.PaddingZeroBits) return false;
        br.seekToMarker();
    };
    return start + br.byte_pos == end;
}

/// True when the reader is at the end of a clean interval: all-1 (or
/// all-0, a known encoder defect) padding, then an RST.
pub fn boundaryClean(br: *const bitstream.BitReader) bool {
    var probe = br.*;
    const marker = probe.finishHuffmanSegment() catch |err| {
        if (err != error.PaddingZeroBits) return false;
        probe.seekToMarker();
        return probe.marker_seen and probe.marker_byte >= 0xD0 and probe.marker_byte <= 0xD7;
    };
    return marker >= 0xD0 and marker <= 0xD7;
}

fn allClean(data: []const u8, layout: *const Layout, books: *const Books, failing: []const u64, good: []const u64) bool {
    for (failing) |s| if (!clean(data, @intCast(s), layout, books, null)) return false;
    for (good) |s| if (!clean(data, @intCast(s), layout, books, null)) return false;
    return true;
}

/// A symbol a table of `class` can hold in a `kind` scan.
fn plausible(class: Class, v: u8, layout: *const Layout) bool {
    if (class == .dc) return v <= if (layout.kind == .lossless) 16 else layout.precision + 3;
    const size = v & 0x0F;
    if (size == 0) return v == 0x00 or v == 0xF0 or layout.kind == .ac_first;
    return size <= layout.precision + 2;
}

/// Search for one edit (a symbol set to another value, or two symbols
/// swapped) to one table the scan reads that makes every interval at
/// `failing` decode cleanly and keeps those at `good` clean. `scan_at` is
/// the scan's file offset (tables are the latest defined before it).
pub fn search(data: []const u8, scan_at: usize, layout: Layout, failing: []const u64, good: []const u64, recent_failed: usize) ?Repair {
    if (failing.len == 0) return null;
    var books: Books = .{ .{ .{}, .{}, .{}, .{} }, .{ .{}, .{}, .{}, .{} } };
    for (layout.blocks[0..layout.n_blocks]) |blk| {
        if (layout.kind != .ac_first and !books[0][blk.dc].loaded) {
            books[0][blk.dc] = Codebook.load(data, tableRange(data, scan_at, .{ .class = .dc, .id = blk.dc }) orelse return null);
        }
        if ((layout.kind == .sequential or layout.kind == .ac_first) and !books[1][blk.ac].loaded) {
            books[1][blk.ac] = Codebook.load(data, tableRange(data, scan_at, .{ .class = .ac, .id = blk.ac }) orelse return null);
        }
    }
    // The entries the first failing interval reads before its fault.
    var rec: Recorder = .{};
    if (clean(data, @intCast(failing[0]), &layout, &books, &rec)) return null;
    var found: ?Repair = null;
    for (rec.list[0..rec.n]) |c| {
        const book = &books[@intFromEnum(c.class)][c.id];
        const was = book.symbols[c.index];
        for (0..256) |v| {
            const to: u8 = @intCast(v);
            if (to == was or !plausible(c.class, to, &layout)) continue;
            book.symbols[c.index] = to;
            if (allClean(data, &layout, &books, failing, good)) {
                if (found == null) found = .{
                    .table = .{ .class = c.class, .id = c.id },
                    .edit = .{ .set = .{ .at = book.sym_at + c.index, .index = c.index, .from = was, .to = to } },
                    .recent_failed = recent_failed,
                    .sampled = failing.len,
                    .kept = good.len,
                };
                const f = &found.?;
                if (f.edit.set.at == book.sym_at + c.index and f.table.class == c.class and f.table.id == c.id) {
                    if (f.n_values < f.values.len) {
                        f.values[f.n_values] = to;
                        f.n_values += 1;
                    }
                } else f.elsewhere += 1;
            }
        }
        book.symbols[c.index] = was;
    }
    if (found == null) {
        // Two symbols of one table swapped.
        for (rec.list[0..rec.n], 0..) |a, i| for (rec.list[i + 1 .. rec.n]) |b| {
            if (a.class != b.class or a.id != b.id) continue;
            const book = &books[@intFromEnum(a.class)][a.id];
            std.mem.swap(u8, &book.symbols[a.index], &book.symbols[b.index]);
            if (book.symbols[a.index] != book.symbols[b.index] and allClean(data, &layout, &books, failing, good)) {
                if (found) |*f| f.elsewhere += 1 else found = .{
                    .table = .{ .class = a.class, .id = a.id },
                    .edit = .{ .swap = .{ .at = .{ book.sym_at + a.index, book.sym_at + b.index }, .index = .{ a.index, b.index }, .value = .{ book.symbols[b.index], book.symbols[a.index] } } },
                    .recent_failed = recent_failed,
                    .sampled = failing.len,
                    .kept = good.len,
                };
            }
            std.mem.swap(u8, &book.symbols[a.index], &book.symbols[b.index]);
        };
    }
    return found;
}

test "tableRange finds the latest definition before the scan" {
    // SOI, DHT (AC 0: one code), DHT (AC 0 again, two codes), SOS.
    const data = [_]u8{ 0xFF, 0xD8 } ++
        [_]u8{ 0xFF, 0xC4, 0, 20, 0x10, 1 } ++ [_]u8{0} ** 15 ++ [_]u8{0x00} ++
        [_]u8{ 0xFF, 0xC4, 0, 21, 0x10, 2 } ++ [_]u8{0} ** 15 ++ [_]u8{ 0x00, 0x01 } ++
        [_]u8{ 0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 63, 0 };
    const sos = 2 + 22 + 23;
    try std.testing.expectEqual(@as(?[2]usize, .{ 2 + 22 + 4, 2 + 22 + 4 + 18 }), tableRange(&data, sos, .{ .class = .ac, .id = 0 }));
    try std.testing.expectEqual(@as(?[2]usize, null), tableRange(&data, sos, .{ .class = .dc, .id = 0 }));
}

test "the canonical decode returns the symbol index" {
    // Codes 0 (len 1), 10 and 11 (len 2): symbols at indexes 0, 1, 2.
    const data = [_]u8{ 0xFF, 0xC4, 0, 22, 0x00, 1, 2 } ++ [_]u8{0} ** 14 ++ [_]u8{ 7, 8, 9 };
    const b = Codebook.load(&data, .{ 4, 4 + 16 + 3 });
    try std.testing.expectEqualSlices(u8, &.{ 7, 8, 9 }, b.symbols[0..b.total]);
    const stream = [_]u8{ 0b0101_1111, 0xFF, 0xD9 }; // 0, 10, 11, then padding
    var br = bitstream.BitReader.init(&stream);
    try std.testing.expectEqual(@as(?usize, 0), b.decode(&br));
    try std.testing.expectEqual(@as(?usize, 1), b.decode(&br));
    try std.testing.expectEqual(@as(?usize, 2), b.decode(&br));
}
