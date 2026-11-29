//! The SOF3 validator's walk past faults (owner, 2026-11-28: "If it is
//! possible to record an error and try to parse past it, I think we
//! should"). It does what the decoders do in tolerant mode: a fault records
//! its finding and abandons only the rest of its restart interval, and the
//! walk resumes at the next RST. Data left before the expected RST belongs
//! to the interval (restart_resync.zig); a wrong RST is resynchronized as
//! libjpeg does; and evidence of a damaged Huffman table stops the scan
//! (section_watch.zig). After any fault the samples may be the damage's, so
//! the range check (78) stands down.

const std = @import("std");
const bitstream = @import("bitstream.zig");
const findings_mod = @import("findings.zig");
const errors = @import("../core/errors.zig");
const SectionWatch = @import("section_watch.zig").SectionWatch;
const table_repair = @import("table_repair.zig");
const restart_resync = @import("restart_resync.zig");
const zeroPadMarker = @import("lossless_validate.zig").zeroPadMarker;

const Error = errors.DecodeError;
const BitReader = bitstream.BitReader;

fn isRst(m: u8) bool {
    return m >= 0xd0 and m <= 0xd7;
}

fn nextRst(m: u8) u8 {
    return 0xd0 + ((m - 0xd0 + 1) & 7);
}

pub const Walk = struct {
    /// File offset of the scan's first entropy byte.
    start: usize,
    sink: *findings_mod.FindingsSink,
    /// What one restart interval codes, for the repair search.
    layout: table_repair.Layout,
    /// The rest of the current interval is not read.
    abandoned: bool = false,
    /// A fault anywhere in the scan.
    faulted: bool = false,
    expected: u8 = 0xd0,
    interval_start: u64,
    watch: SectionWatch = .{},

    pub fn init(start: usize, sink: *findings_mod.FindingsSink, layout: table_repair.Layout) Walk {
        var w: Walk = .{ .start = start, .sink = sink, .layout = layout, .interval_start = start };
        for (layout.blocks[0..layout.n_blocks]) |b| w.watch.use(.{ .class = .dc, .id = b.dc });
        return w;
    }

    /// A fault in the current interval that `err` reports (BackendError
    /// once its finding is recorded): abandon the rest of the interval.
    /// Errors that end the walk (the data ends, a DNL, no memory) pass
    /// through.
    pub fn fault(self: *Walk, br: *BitReader, err: Error, table: u8) Error!void {
        if (err != error.BackendError) return err;
        self.watch.reading = .{ .class = .dc, .id = @truncate(table) };
        self.watch.fault();
        self.faulted = true;
        self.abandoned = true;
        br.abandonToMarker();
    }

    /// A restart boundary: judge the interval that ends here, then find and
    /// check the RST that opens the next.
    pub fn boundary(self: *Walk, data: []const u8, br: *BitReader) Error!void {
        const failed = self.abandoned or !table_repair.boundaryClean(br);
        if (try self.watch.atBoundary(data, self.start, &self.layout, failed, self.interval_start, self.start + br.byte_pos, self.sink)) {
            br.skipToScanEnd();
            self.abandoned = true;
            self.faulted = true;
        }
        // After an abandoned interval the reader is at the next marker; any
        // but an RST ends the scan's data, so its later intervals stay
        // abandoned.
        if (self.abandoned and !(br.marker_seen and isRst(br.marker_byte))) {
            if (!br.marker_seen) return error.TruncatedStream;
            if (br.marker_byte == 0xdc) return error.NotImplemented;
            // Those intervals are not data, so they are not judged either.
            self.watch.stopped = true;
            self.expected = nextRst(self.expected);
            return;
        }
        if (!self.abandoned and try self.close(br, self.expected, "invalid lossless Huffman entropy at restart boundary")) {
            self.expected = nextRst(self.expected);
            return self.begin(br, false);
        }
        try self.openInterval(br);
    }

    /// The RST that opens the next interval, at the reader or not.
    fn openInterval(self: *Walk, br: *BitReader) Error!void {
        var buf: [96]u8 = undefined;
        if (!br.marker_seen) {
            if (br.byte_pos + 1 >= br.data.len) return error.TruncatedStream;
            // The next marker is not the RST expected (restart_resync.zig),
            // so this one is missing, and the data that follows is the next
            // interval's.
            try self.sink.emitExact(.fail, .restart_marker_missing, self.start + br.byte_pos, std.fmt.bufPrint(&buf, "no marker where RST{d} belongs; the data that follows is read as the next interval", .{self.expected - 0xd0}) catch buf[0..0]);
            return self.begin(br, false);
        }
        var reported = false;
        while (br.marker_seen and br.marker_byte != self.expected) {
            const m = br.marker_byte;
            if (m == 0xdc) return error.NotImplemented;
            self.faulted = true;
            if (!isRst(m)) {
                // As on the sequential path, EOI is a truncation and another
                // marker 56: the scan's data ends here, and its later
                // intervals stay abandoned.
                if (m == 0xd9) {
                    try self.sink.emitExact(.fail, .truncated_stream, self.start + br.byte_pos, "EOI where a restart marker and further restart intervals belong");
                } else try self.sink.emitExact(.fail, .restart_marker_missing, self.start + br.byte_pos, std.fmt.bufPrint(&buf, "marker 0x{x:0>2} where RST{d} belongs", .{ m, self.expected - 0xd0 }) catch buf[0..0]);
                self.abandoned = true;
                self.expected = nextRst(self.expected);
                return;
            }
            // A wrong RSTm is 57, once per boundary.
            if (!reported) try self.sink.emitExact(.fail, .restart_marker_unexpected, self.start + br.byte_pos, std.fmt.bufPrint(&buf, "expected RST{d} (0x{x:0>2}) but got RST{d} (0x{x:0>2})", .{ self.expected - 0xd0, self.expected, m - 0xd0, m }) catch buf[0..0]);
            reported = true;
            // libjpeg's jpeg_resync_to_restart (restart_resync.zig).
            switch (restart_resync.decide(br, self.expected)) {
                .ahead => {
                    self.expected = nextRst(self.expected);
                    return self.begin(br, true);
                },
                .behind => {
                    br.skipPastMarker();
                    br.abandonToMarker();
                },
                .take => break,
            }
        }
        if (!br.marker_seen) return error.TruncatedStream;
        br.skipPastMarker();
        self.expected = nextRst(self.expected);
        self.begin(br, false);
    }

    fn begin(self: *Walk, br: *const BitReader, abandoned: bool) void {
        self.abandoned = abandoned;
        self.interval_start = self.start + br.byte_pos;
    }

    /// The end of an interval (or scan) read to its last sample: check the
    /// pad bits and find the closing marker. A fault is recorded; whole
    /// bytes after valid padding are skipped (FAIL 8, as libjpeg skips
    /// them), and other data before the marker that closes this data is
    /// too (`expected`, null at a scan's end; restart_resync.zig).
    /// True when the expected RST is missing and the bytes after the
    /// padding are the next interval's: the reader is at them.
    fn close(self: *Walk, br: *BitReader, expected: ?u8, generic: []const u8) Error!bool {
        var probe = br.*;
        const err = if (probe.finishHuffmanSegment()) |_| {
            br.* = probe;
            return false;
        } else |e| e;
        // Whole bytes after valid padding: extraneous when the marker after
        // them closes this data (FAIL 8, skipped as libjpeg does); otherwise
        // the expected RST is missing and they are the next interval (56).
        if (err == error.InvalidEntropyBoundary) if (br.trailingBytesAfterPadding()) |t| {
            self.faulted = true;
            return restart_resync.trailingBytes(br, self.start, expected, t, self.sink);
        };
        if (zeroPadMarker(br, err, self.start, self.sink)) |_| return false else |e| switch (e) {
            error.BackendError, error.TruncatedStream => {},
            else => return e,
        }
        self.faulted = true;
        // zeroPadMarker records the padding faults; other leftover data gets
        // the generic FAIL.
        if (err == error.InvalidEntropyBoundary) {
            try self.sink.emit(.fail, .huffman_table_corrupt, @intCast(self.start + br.byte_pos), generic);
        }
        try restart_resync.toExpectedRst(br, self.start, expected, err == error.PaddingZeroBits, self.sink);
        br.seekToMarker();
        return false;
    }

    /// After the scan's last MCU: the marker that ends its data. An RST
    /// there is 57; the walk then moves to the scan's end.
    /// `data` is the whole file, as for `boundary`.
    pub fn end(self: *Walk, data: []const u8, br: *BitReader) Error!void {
        if (!self.abandoned) _ = try self.close(br, null, "invalid lossless Huffman entropy at scan end");
        if (!br.marker_seen) return error.TruncatedStream;
        if (br.marker_byte == 0xdc) return error.NotImplemented;
        if (isRst(br.marker_byte)) {
            // Where the scan's data should end. Without a restart interval no
            // RST belongs anywhere; after an abandoned interval where it
            // stands relative to the MCUs is unknown.
            const detail = if (self.layout.mcus == 0)
                "restart marker in a scan without a restart interval (DRI 0)"
            else if (self.abandoned)
                "restart marker where the scan's data should end"
            else
                "restart marker after the final MCU of the scan";
            try self.sink.emitExact(.fail, .restart_marker_unexpected, self.start + br.byte_pos, detail);
            self.faulted = true;
            br.skipToScanEnd();
            if (!br.marker_seen) return error.TruncatedStream;
        }
        // Sparse damage the evidence did not stop the scan for (validate,
        // 2026-11-29): name the table when one edit explains it.
        try self.watch.atScanEnd(data, self.start, &self.layout, self.sink);
    }
};
