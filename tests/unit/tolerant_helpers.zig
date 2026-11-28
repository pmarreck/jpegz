//! Helpers for the tolerant-decoding tests: Huffman codes from DHT tables, the parts of a JPEG's frame and scans the tests encode against, restart intervals, and a bit writer with byte stuffing.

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

/// The parts of a file the encoder below needs (sequential, progressive or
/// lossless Huffman).
pub const Parsed = struct {
    dc: [4]Table = .{ .{}, .{}, .{}, .{} },
    ac: [4]Table = .{ .{}, .{}, .{}, .{} },
    width: usize = 0,
    height: usize = 0,
    precision: u8 = 0,
    ids: [4]u8 = undefined,
    sampling: [4][2]usize = undefined,
    nf: usize = 0,
    restart: usize = 0,
    scans: [16]Scan = undefined,
    ns: usize = 0,

    pub fn of(data: []const u8) Parsed {
        var p: Parsed = .{};
        var pos: usize = 2;
        while (pos + 4 <= data.len) {
            const marker = data[pos + 1];
            const len = (@as(usize, data[pos + 2]) << 8) | data[pos + 3];
            const body = data[pos + 4 .. pos + 2 + len];
            switch (marker) {
                0xc0, 0xc1, 0xc2, 0xc3 => {
                    p.precision = body[0];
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
    pub fn mcus(self: *const Parsed, s: Scan) struct { count: usize, blocks: [4]usize } {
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
pub fn interval(data: []const u8, entropy: usize, i: usize) [2]usize {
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

pub const Bits = struct {
    out: std.ArrayList(u8) = .empty,
    acc: u8 = 0,
    n: u4 = 0,

    pub fn put(self: *Bits, allocator: std.mem.Allocator, c: Code) !void {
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

    pub fn finish(self: *Bits, allocator: std.mem.Allocator) ![]u8 {
        while (self.n != 0) try self.put(allocator, .{ .bits = 1, .len = 1 });
        return self.out.toOwnedSlice(allocator);
    }
};

pub fn splice(allocator: std.mem.Allocator, data: []const u8, span: [2]usize, with: []const u8) ![]u8 {
    return std.mem.concat(allocator, u8, &.{ data[0..span[0]], with, data[span[1]..] });
}
