//! Repeated restart-interval failures (owner, 2026-11-28). Tolerant
//! decoding abandons a damaged restart interval and resumes at the next,
//! so damage in a Huffman table every interval uses would fail every
//! interval and report each. Owner: "Use a heuristic, with evidence", and
//! "we try to aim for correctness, but also transparency."
//!
//! A scan stops only on evidence of table damage:
//! - When more than 75% of the latest 16 intervals failed, a repair search
//!   (table_repair.zig) looks for one edit to one Huffman table that makes
//!   sampled failing intervals decode cleanly. Found, it names the table,
//!   the byte and the value, and the scan stops.
//! - Otherwise the scan stops only when more than 75% of at least 16
//!   intervals spanning at least 16 KiB of entropy data failed: failures
//!   that persist that far are a codebook's, not a burst's. The finding then
//!   lists every table the scan uses, since which one is damaged is unknown.
//! A burst of damage over many small intervals meets neither, so decoding
//! continues past it.

const std = @import("std");
const FindingsSink = @import("findings.zig").FindingsSink;
const repair_mod = @import("table_repair.zig");

/// The latest intervals that can call for a repair search, and how many of
/// them must fail (more than 75%).
pub const window_len = 16;
pub const fail_threshold = 13;
/// Entropy data that failures must span, besides `window_len` intervals,
/// to stop a scan without a repair. A lost disk sector (512 bytes) or
/// flash page (4 KiB) is shorter.
pub const persist_bytes = 16 * 1024;
/// Failed intervals a scan the evidence did not stop must have before the
/// scan-end search may name a table (validate, 2026-11-29). With fewer, a
/// table edit that happens to parse damaged entropy data cleanly is too
/// likely: over 21,600 cases of entropy-only damage, the false names fell
/// from 289 at a floor of 2 to 58, 10, 4 and none at 6, while 320 of 3,600
/// table-damage cases were still named exactly (docs/measurements/
/// huffman-table-damage-2026-11-29.md).
pub const scan_end_floor = 6;

/// A scan-end edit is named only when the intervals that decode cleanly
/// with the file's tables and read its entries number at most this many
/// times the failing intervals that do. An edit nearly every clean
/// interval reads, and that explains only a few failures, is a chance fit
/// (resynchronization lets misread intervals end cleanly). Over the
/// 21,600 + 3,600 sweep, and again on held-out seeds, true names read
/// at most 7.8 clean intervals per failing one, and false names at least
/// 9.5 (docs/measurements/huffman-table-damage-2026-11-29.md). The held-out
/// run found one false name at floor 6 with no weight; this removes it,
/// losing no true name in either run.
pub const scan_end_read_weight = 8;
const ring_len = 1024;

pub const Class = repair_mod.Class;
pub const Table = repair_mod.Table;

pub const Verdict = enum {
    /// Keep decoding.
    none,
    /// Most of the latest intervals failed: run the repair search.
    suspect,
    /// Failures persisted across `persist_bytes`: stop without a repair.
    persistent,
};

pub const SectionWatch = struct {
    /// The latest intervals: whether each failed, where it started (file
    /// offset), and its length in bytes.
    failed: [ring_len]bool = undefined,
    start: [ring_len]u64 = undefined,
    bytes: [ring_len]u32 = undefined,
    /// Ring position of the oldest interval in the byte window, and the
    /// window's size, failures and bytes.
    head: usize = 0,
    count: usize = 0,
    count_failed: usize = 0,
    total_bytes: u64 = 0,
    /// Every interval recorded so far (the newest is at `next - 1`).
    next: usize = 0,
    /// The tables the scan's header names.
    uses: [2][4]bool = .{ .{false} ** 4, .{false} ** 4 },
    /// The table being read now, kept current by the block decoder.
    reading: ?Table = null,
    /// Faults (and premature ends) that surfaced while each table was read.
    faults: [2][4]u16 = .{ .{0} ** 4, .{0} ** 4 },
    searched: bool = false,
    stopped: bool = false,
    /// For the scan-end search: how many recorded intervals failed in the
    /// whole scan, and the first failing and good ones as samples.
    scan_failed: usize = 0,
    fail_starts: [16]u64 = undefined,
    n_fail_starts: usize = 0,
    good_starts: [3]u64 = undefined,
    n_good_starts: usize = 0,

    /// The scan decodes with table `t`.
    pub fn use(self: *SectionWatch, t: Table) void {
        self.uses[@intFromEnum(t.class)][t.id] = true;
    }

    /// A fault (or premature end) in the current interval.
    pub fn fault(self: *SectionWatch) void {
        const t = self.reading orelse return;
        const n = &self.faults[@intFromEnum(t.class)][t.id];
        n.* +|= 1;
    }

    /// At the end of an interval that began at file offset `start` and ends
    /// at `end`: record it and say what to do.
    pub fn endInterval(self: *SectionWatch, failed: bool, start: u64, end: u64) Verdict {
        if (self.stopped) return .none;
        self.scan_failed += @intFromBool(failed);
        if (failed and self.n_fail_starts < self.fail_starts.len) {
            self.fail_starts[self.n_fail_starts] = start;
            self.n_fail_starts += 1;
        } else if (!failed and self.n_good_starts < self.good_starts.len) {
            self.good_starts[self.n_good_starts] = start;
            self.n_good_starts += 1;
        }
        const slot = self.next % ring_len;
        if (self.count == ring_len) self.drop();
        self.failed[slot] = failed;
        self.start[slot] = start;
        self.bytes[slot] = @intCast(@min(end -| start, std.math.maxInt(u32)));
        self.next += 1;
        self.count += 1;
        self.count_failed += @intFromBool(failed);
        self.total_bytes += self.bytes[slot];
        // Keep the shortest window of the latest intervals that still holds
        // window_len of them and persist_bytes of data.
        while (self.count > window_len and self.total_bytes - self.bytes[self.head] >= persist_bytes) self.drop();
        // The search comes first: with intervals of 1 KiB or more, the
        // failures persist by the time a window of them can call for it,
        // and a repair that names the damage beats a list of suspects.
        if (!self.searched and self.recentFailures() >= fail_threshold) {
            self.searched = true;
            return .suspect;
        }
        if (self.persists()) {
            self.stopped = true;
            return .persistent;
        }
        return .none;
    }

    /// More than 75% of at least window_len intervals spanning at least
    /// persist_bytes failed.
    fn persists(self: *const SectionWatch) bool {
        return self.count >= window_len and self.total_bytes >= persist_bytes and self.count_failed * 4 > self.count * 3;
    }

    /// At a restart boundary of a tolerant walk: record the interval that
    /// began at file offset `start` and ends at `end`, run the repair search
    /// when called for (`layout` null means the scan has none), and record
    /// the finding when the evidence stops the scan. True when it does: the
    /// caller then leaves the rest of the scan undecoded.
    pub fn atBoundary(self: *SectionWatch, data: []const u8, scan_at: usize, layout: ?*const repair_mod.Layout, failed: bool, start: u64, end: u64, sink: ?*FindingsSink) !bool {
        if (self.stopped) return false;
        switch (self.endInterval(failed, start, end)) {
            .none => return false,
            .suspect => repaired: {
                if (layout) |l| {
                    var fb: [16]u64 = undefined;
                    var gb: [3]u64 = undefined;
                    if (repair_mod.search(data, scan_at, l.*, self.samples(true, &fb), self.samples(false, &gb), self.recentFailures())) |r| {
                        try self.reportRepair(sink, r, data, scan_at);
                        break :repaired;
                    }
                }
                // No repair: failures that already persist stop the scan.
                if (!self.persists()) return false;
                try self.reportPersistent(sink, data, scan_at);
            },
            .persistent => try self.reportPersistent(sink, data, scan_at),
        }
        self.stopped = true;
        return true;
    }

    /// At the end of a scan that the evidence did not stop: when at least
    /// `scan_end_floor` of its recorded intervals (each ends in an RST)
    /// failed, run the same repair search over samples from the whole scan,
    /// and when one edit explains them all and keeps every other interval
    /// clean, record the finding (validate, 2026-11-29: 51 FAIL, not exact).
    /// Sparse damage, too thin to stop a scan, gets named this way.
    pub fn atScanEnd(self: *SectionWatch, data: []const u8, scan_at: usize, layout: ?*const repair_mod.Layout, sink: ?*FindingsSink) !void {
        if (self.stopped or self.scan_failed < scan_end_floor) return;
        const l = layout orelse return;
        const r = repair_mod.search(data, scan_at, l.*, self.fail_starts[0..self.n_fail_starts], self.good_starts[0..self.n_good_starts], self.scan_failed) orelse return;
        // The edit must hold over the whole scan: every interval that ends
        // in an RST decodes cleanly with it, the failing ones and the rest.
        if (r.intervals == 0 or r.fit < r.intervals) return;
        const reads = repair_mod.readCounts(data, scan_at, l.*, r);
        if (reads[0] > scan_end_read_weight * reads[1]) return;
        try self.reportRepairAs(.scan_end, sink, r, data, scan_at);
    }

    fn drop(self: *SectionWatch) void {
        self.count -= 1;
        self.count_failed -= @intFromBool(self.failed[self.head]);
        self.total_bytes -= self.bytes[self.head];
        self.head = (self.head + 1) % ring_len;
    }

    /// Failures among the latest window_len intervals.
    pub fn recentFailures(self: *const SectionWatch) usize {
        if (self.next < window_len) return 0;
        var n: usize = 0;
        for (self.next - window_len..self.next) |i| n += @intFromBool(self.failed[i % ring_len]);
        return n;
    }

    /// Start offsets of up to `out.len` of the latest window_len intervals
    /// that failed (or, with `want_failed` false, that decoded).
    pub fn samples(self: *const SectionWatch, want_failed: bool, out: []u64) []u64 {
        var n: usize = 0;
        var i = self.next;
        while (i > self.next -| window_len and n < out.len) {
            i -= 1;
            if (self.failed[i % ring_len] != want_failed) continue;
            out[n] = self.start[i % ring_len];
            n += 1;
        }
        return out[0..n];
    }

    /// The finding for a repair the search found: FAIL 51, not exact, at
    /// the edited byte.
    pub fn reportRepair(self: *const SectionWatch, sink: ?*FindingsSink, r: repair_mod.Repair, data: []const u8, scan_at: usize) !void {
        return self.reportRepairAs(.stop, sink, r, data, scan_at);
    }

    /// The repair finding when the evidence stops the scan (`stop`), or at
    /// the end of a scan it did not stop (`scan_end`).
    fn reportRepairAs(self: *const SectionWatch, comptime form: enum { stop, scan_end }, sink: ?*FindingsSink, r: repair_mod.Repair, data: []const u8, scan_at: usize) !void {
        const s = sink orelse return;
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const range = repair_mod.tableRange(data, scan_at, r.table).?;
        switch (form) {
            .stop => w.print("decoding stopped: {d} of the last {d} restart intervals did not decode correctly, and ", .{ r.recent_failed, window_len }) catch {},
            .scan_end => w.print("{d} of the scan's {d} restart intervals that end in an RST did not decode correctly, and ", .{ r.recent_failed, r.intervals }) catch {},
        }
        if (r.n_ties == 0) {
            w.print("one edit to canonical Huffman table {s} {d} (bytes {d} to {d}) makes the {d} sampled failing intervals decode cleanly", .{ name(r.table.class), r.table.id, range[0], range[1], r.sampled }) catch {};
            if (r.kept > 0) w.print(" and keeps the {d} sampled good interval{s} clean", .{ r.kept, if (r.kept == 1) "" else "s" }) catch {};
            w.writeAll(": ") catch {};
            writeEdit(&w, r.edit, r.values[0..r.n_values]);
            w.print("; with it, {d} of the scan's {d} intervals that end in an RST decode cleanly; damage to that table hypothesized", .{ r.fit, r.intervals }) catch {};
        } else {
            // Edits to different tables fit equally: name each, claim none.
            w.print("edits to {d} different canonical Huffman tables each make the {d} sampled failing intervals decode cleanly", .{ r.n_ties + 1, r.sampled }) catch {};
            if (r.kept > 0) w.print(" and keep the {d} sampled good interval{s} clean", .{ r.kept, if (r.kept == 1) "" else "s" }) catch {};
            w.print(", and {d} of the scan's {d} intervals that end in an RST: ", .{ r.fit, r.intervals }) catch {};
            w.print("in {s} {d} (bytes {d} to {d}), ", .{ name(r.table.class), r.table.id, range[0], range[1] }) catch {};
            writeEdit(&w, r.edit, r.values[0..r.n_values]);
            for (r.ties[0..r.n_ties]) |t| {
                const tr = repair_mod.tableRange(data, scan_at, t.table).?;
                w.print("; or in {s} {d} (bytes {d} to {d}), ", .{ name(t.table.class), t.table.id, tr[0], tr[1] }) catch {};
                writeEdit(&w, t.edit, switch (t.edit) {
                    .set => |e| &.{e.to},
                    .swap => &.{},
                });
            }
            w.writeAll("; damage to one of those tables hypothesized, which one not determined") catch {};
        }
        // Other edits that pass the samples, by how well they fit the scan.
        if (r.elsewhere + r.weaker > 0) {
            var sep: []const u8 = " (";
            if (r.elsewhere > 0) {
                w.print("{s}{d} other passing edit{s} as many", .{ sep, r.elsewhere, if (r.elsewhere == 1) " fits" else "s fit" }) catch {};
                sep = "; ";
            }
            if (r.weaker > 0) w.print("{s}{d} other passing edit{s} fewer", .{ sep, r.weaker, if (r.weaker == 1) " fits" else "s fit" }) catch {};
            w.writeAll(")") catch {};
        }
        self.faultsRead(&w);
        const at = switch (r.edit) {
            .set => |e| e.at,
            .swap => |e| e.at[0],
        };
        try s.emit(.fail, .huffman_table_corrupt, @intCast(at), w.buffered());
    }

    /// One edit, e.g. "reading byte 234 (symbol 3) as 0x00 instead of 0x0B";
    /// `values` lists every value a set edit fits with.
    fn writeEdit(w: *std.Io.Writer, edit: repair_mod.Edit, values: []const u8) void {
        switch (edit) {
            .set => |e| {
                w.print("reading byte {d} (symbol {d}) as ", .{ e.at, e.index }) catch {};
                for (values, 0..) |v, i| w.print("{s}0x{X:0>2}", .{ if (i == 0) "" else " or ", v }) catch {};
                w.print(" instead of 0x{X:0>2}", .{e.from}) catch {};
            },
            .swap => |e| w.print("swapping bytes {d} and {d} (symbols {d} and {d}, 0x{X:0>2} and 0x{X:0>2})", .{ e.at[0], e.at[1], e.index[0], e.index[1], e.value[0], e.value[1] }) catch {},
        }
    }

    /// The finding when failures persisted with no repair: FAIL 51, not
    /// exact, at the start of the first listed table's definition.
    pub fn reportPersistent(self: *const SectionWatch, sink: ?*FindingsSink, data: []const u8, scan_at: usize) !void {
        const s = sink orelse return;
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var offset: ?usize = null;
        w.print("decoding stopped after {d} of the last {d} restart intervals ({d} bytes, more than 75%) did not decode correctly, which no single edit to a Huffman table explains; damage to ", .{ self.count_failed, self.count, self.total_bytes }) catch {};
        var used: usize = 0;
        for (self.uses) |row| for (row) |u| {
            used += @intFromBool(u);
        };
        w.writeAll(if (used == 1) "the scan's canonical Huffman table hypothesized:" else "one of the scan's canonical Huffman tables hypothesized:") catch {};
        var first = true;
        for (0..2) |c| for (0..4) |id| {
            if (!self.uses[c][id]) continue;
            const t: Table = .{ .class = @enumFromInt(c), .id = @intCast(id) };
            w.print("{s} {s} {d} ", .{ if (first) "" else ",", name(t.class), t.id }) catch {};
            first = false;
            if (repair_mod.tableRange(data, scan_at, t)) |r| {
                if (offset == null or r[0] < offset.?) offset = r[0];
                w.print("(bytes {d} to {d})", .{ r[0], r[1] }) catch {};
            } else w.writeAll("(no DHT before the scan defines it)") catch {};
        };
        self.faultsRead(&w);
        try s.emit(.fail, .huffman_table_corrupt, @intCast(offset orelse scan_at), w.buffered());
    }

    /// Where the faults surfaced, which need not be the damaged table.
    fn faultsRead(self: *const SectionWatch, w: *std.Io.Writer) void {
        w.writeAll("; faults surfaced while reading") catch {};
        var any = false;
        for (0..2) |c| for (0..4) |id| {
            const n = self.faults[c][id];
            if (n == 0) continue;
            w.print("{s} {s} {d}: {d}", .{ if (any) "," else "", name(@enumFromInt(c)), id, n }) catch {};
            any = true;
        };
        if (!any) w.writeAll(" no table") catch {};
    }
};

pub fn name(class: Class) []const u8 {
    return if (class == .dc) "DC" else "AC";
}

test "a repair search is called for when more than 75% of the latest 16 intervals fail" {
    var w: SectionWatch = .{};
    // 12 of 16 is 75%: not more.
    for (0..16) |i| try std.testing.expectEqual(Verdict.none, w.endInterval(i % 4 != 0, i * 10, i * 10 + 10));
    try std.testing.expectEqual(Verdict.suspect, w.endInterval(true, 160, 170));
    try std.testing.expectEqual(Verdict.none, w.endInterval(true, 170, 180)); // once
    var buf: [4]u64 = undefined;
    try std.testing.expectEqualSlices(u64, &.{ 170, 160, 150, 140 }, w.samples(true, &buf));
    try std.testing.expectEqualSlices(u64, &.{ 120, 80 }, w.samples(false, buf[0..2]));
}

test "a scan stops without a repair only when failures span 16 intervals and 16 KiB" {
    // A burst: 40 failed intervals of 100 bytes (4,000 bytes) does not stop.
    var w: SectionWatch = .{};
    for (0..40) |i| try std.testing.expect(w.endInterval(true, i * 100, i * 100 + 100) != .persistent);
    // Failures that keep going past 16 KiB do.
    var stopped = false;
    for (40..400) |i| if (w.endInterval(true, i * 100, i * 100 + 100) == .persistent) {
        stopped = true;
        try std.testing.expectEqual(@as(usize, 163), i); // 164 intervals, 16,400 bytes
        break;
    };
    try std.testing.expect(stopped);
    // A mostly clean stretch never stops, however long.
    var clean: SectionWatch = .{};
    for (0..1000) |i| try std.testing.expect(clean.endInterval(i % 2 == 0, i * 100, i * 100 + 100) != .persistent);
}
