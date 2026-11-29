//! Progressive scan decoding: restart handling, recovery, and one scan's MCU loop.

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("../core/errors.zig");
const types = @import("../core/types.zig");
const bitstream = @import("bitstream.zig");
const huffman = @import("huffman.zig");
const idct = @import("idct.zig");
const color = @import("color.zig");
const cmyk_mod = @import("cmyk.zig");
const findings_mod = @import("findings.zig");
const jpeg_markers = @import("jpeg_markers.zig");
const dbg = @import("progressive.zig").dbg;
const FrameInfo = @import("progressive.zig").FrameInfo;
const ScanInfo = @import("progressive.zig").ScanInfo;
const Error = @import("progressive.zig").Error;
const DecodeOptions = @import("progressive.zig").DecodeOptions;
const decodeProgressiveBlock = @import("progressive_block.zig").decodeProgressiveBlock;
const SectionWatch = @import("section_watch.zig").SectionWatch;
const table_repair = @import("table_repair.zig");
const restart_resync = @import("restart_resync.zig");

/// T.81 §F.2.1.3.2: at every restart-interval boundary, the entropy
/// stream is realigned: bit buffer flushed to the next byte boundary,
/// the upcoming RSTm marker (FF D0..D7) consumed, predictors reset.
/// For progressive scans, we additionally reset `eob_run` (an
/// EOB-run state that persists ACROSS blocks within a scan but
/// MUST NOT cross a restart marker).
fn handleRestart(
    br: *bitstream.BitReader,
    base: usize,
    prev_dc: *[3]i16,
    eob_run: *u32,
    expected_rst: *u8,
    recovery: *ScanRecovery,
) Error!bool {
    const options = recovery.options;
    var zero_padding = false;
    if (!recovery.truncated) {
        var boundary = br.*;
        // All-zero pad bits are a known encoder defect (finding 63): WARN, continue.
        const finished = boundary.finishHuffmanSegment();
        zero_padding = if (finished) |_| false else |err| err == error.PaddingZeroBits;
        const complete = if (finished) |_| eob_run.* == 0 else |err| zero: {
            if (err == error.PaddingNotOnes) {
                if (options.findings_sink) |sink| try sink.emitExact(.fail, .entropy_padding_not_ones, base + boundary.padByteOffset(), "mixed Huffman pad bits before restart marker (T.81 F.1.2.3)");
                if (!options.lenient) return error.BackendError;
                break :zero eob_run.* == 0;
            }
            if (err != error.PaddingZeroBits or eob_run.* != 0) break :zero false;
            if (options.findings_sink) |sink| try sink.emitZeroPadding(base + boundary.padByteOffset(), boundary.padBitCount());
            break :zero true;
        };
        if (!complete) {
            if (!options.lenient) return error.BackendError;
            const trailing: ?bitstream.BitReader.TrailingBytes = if (finished) |_| null else |err| if (err == error.InvalidEntropyBoundary) boundary.trailingBytesAfterPadding() else null;
            if (options.findings_sink) |sink| {
                // Validate rulings 2026-11-22: an EOB run longer than the
                // interval's blocks is 74 at the interval end; whole bytes
                // after valid padding are FAIL 8 at the first.
                if (eob_run.* != 0) {
                    try sink.emit(.fail, .entropy_decode_invalid, @intCast(base + br.byte_pos), "restart interval end: EOB run continues past its last block");
                } else if (trailing != null) {
                    // Reported below (restart_resync.trailingBytes).
                } else {
                    try sink.emit(.fail, .huffman_table_corrupt, @intCast(base + br.byte_pos), "invalid progressive Huffman entropy at restart boundary");
                }
            }
            // Whole bytes after valid padding: extraneous when the expected
            // RST follows them (FAIL 8, skipped as libjpeg does); otherwise
            // that RST is missing and they are the next interval (56).
            if (eob_run.* == 0) if (trailing) |t| {
                if (try restart_resync.trailingBytes(br, base, expected_rst.*, t, options.findings_sink)) {
                    prev_dc.* = .{ 0, 0, 0 };
                    expected_rst.* = 0xD0 + ((expected_rst.* - 0xD0 + 1) & 0x07);
                    return false;
                }
            };
        }
    }
    // Data left before the expected RST belongs to this interval, even after
    // pad bits the check accepted (restart_resync.zig).
    if (options.lenient) try restart_resync.toExpectedRst(br, base, expected_rst.*, zero_padding, options.findings_sink);
    br.seekToMarker();

    if (!br.marker_seen) {
        if (options.lenient) {
            if (options.findings_sink) |sink| {
                sink.emit(.warn, .restart_marker_missing, @intCast(base + br.byte_pos), "expected RSTm marker not found at restart-interval boundary; continuing with reset DC predictors") catch return error.OutOfMemory;
            }
            prev_dc.* = .{ 0, 0, 0 };
            eob_run.* = 0;
            expected_rst.* = 0xD0 + ((expected_rst.* - 0xD0 + 1) & 0x07);
            return false;
        }
        return error.InvalidMarker;
    }

    var reported = false;
    while (br.marker_seen and br.marker_byte != expected_rst.*) {
        const got_rst = br.marker_byte >= 0xD0 and br.marker_byte <= 0xD7;
        if (options.lenient and got_rst) {
            if (!reported) if (options.findings_sink) |sink| {
                var buf: [96]u8 = undefined;
                const detail = std.fmt.bufPrint(&buf, "expected RST{d} (0x{x:0>2}) but got RST{d} (0x{x:0>2})", .{ expected_rst.* - 0xD0, expected_rst.*, br.marker_byte - 0xD0, br.marker_byte }) catch buf[0..0];
                // Exact: the reader is at the marker.
                sink.emitExact(.warn, .restart_marker_unexpected, base + br.byte_pos, detail) catch return error.OutOfMemory;
            };
            reported = true;
            // libjpeg's jpeg_resync_to_restart, as on the sequential path.
            switch (restart_resync.decide(br, expected_rst.*)) {
                // One or two ahead: leave the marker; the expected interval
                // decodes as empty and later intervals keep their positions.
                .ahead => {
                    prev_dc.* = .{ 0, 0, 0 };
                    eob_run.* = 0;
                    expected_rst.* = 0xD0 + ((expected_rst.* - 0xD0 + 1) & 0x07);
                    return false;
                },
                // One or two behind: stale. Skip to the next marker.
                .behind => {
                    br.skipPastMarker();
                    var i = br.byte_pos;
                    while (i + 1 < br.data.len and !(br.data[i] == 0xFF and br.data[i + 1] != 0x00 and br.data[i + 1] != 0xFF)) i += 1;
                    br.byte_pos = @min(i, br.data.len);
                    br.seekToMarker();
                    continue;
                },
                // The expected marker's place, or too far either way: discard
                // it and keep the count (restart_resync.zig).
                .take => break,
            }
        }
        // Another marker where an RST belongs ends the scan's data in a
        // tolerant decode, as on the sequential path; the picture is kept.
        if (options.lenient and !got_rst and br.marker_byte != 0xDC) {
            if (options.findings_sink) |sink| {
                var buf: [64]u8 = undefined;
                if (br.marker_byte == 0xD9) {
                    try sink.emitExact(.fail, .truncated_stream, base + br.byte_pos, "EOI where a restart marker and further restart intervals belong");
                } else try sink.emitExact(.fail, .restart_marker_missing, base + br.byte_pos, std.fmt.bufPrint(&buf, "marker 0x{x:0>2} where RST{d} belongs", .{ br.marker_byte, expected_rst.* - 0xD0 }) catch buf[0..0]);
            }
            expected_rst.* = 0xD0 + ((expected_rst.* - 0xD0 + 1) & 0x07);
            return true;
        }
        return error.InvalidMarker;
    }
    if (!br.marker_seen) return error.TruncatedStream;

    prev_dc.* = .{ 0, 0, 0 };
    eob_run.* = 0;
    expected_rst.* = 0xD0 + ((expected_rst.* - 0xD0 + 1) & 0x07);
    br.skipPastMarker();
    return false;
}

pub const ScanRecovery = struct {
    options: DecodeOptions,
    /// File offset of the scan's `br.data[0]`.
    base: usize = 0,
    truncated: bool = false,
    /// A fault abandoned the rest of the restart interval (owner,
    /// 2026-11-28); `truncated` is set too, so its blocks are left alone.
    abandoned: bool = false,
    /// Any interval of the scan was abandoned.
    abandoned_any: bool = false,
    /// Repeated interval failures (section_watch.zig).
    watch: SectionWatch = .{},
    /// The fault being handled already has its typed FAIL.
    faulted: bool = false,

    /// An exact FAIL at `byte_pos` within the scan data (validate rulings
    /// 2026-11-22: 74 for a code with no valid decode, 58 for a category past
    /// the precision bound, both at the code's first byte).
    pub fn fault(self: *ScanRecovery, code: errors.FindingCode, byte_pos: usize, comptime fmt: []const u8, args: anytype) Error!void {
        self.faulted = true;
        const s = self.options.findings_sink orelse return;
        var buf: [128]u8 = undefined;
        const detail = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..0];
        s.emitExact(.fail, code, @intCast(self.base + byte_pos), detail) catch return error.OutOfMemory;
    }
};

/// Tolerant decoding, after a block decoder failed with `err`: abandon the
/// rest of the restart interval (or of the scan, without restarts) and
/// resume at the next marker. A fault without its own typed FAIL (a value
/// past 16 bits) records a generic one, so no fault goes unreported. False
/// for a strict decode or another error, which then propagates.
fn abandon(recovery: *ScanRecovery, br: *bitstream.BitReader, err: Error) Error!bool {
    if (!recovery.options.lenient or err != error.BackendError) return false;
    if (!recovery.faulted) if (recovery.options.findings_sink) |s| {
        s.emit(.fail, .huffman_table_corrupt, @intCast(recovery.base + br.byte_pos), "progressive entropy data decodes to a value past 16 bits") catch return error.OutOfMemory;
    };
    recovery.faulted = false;
    recovery.watch.fault();
    br.abandonToMarker();
    recovery.abandoned = true;
    recovery.abandoned_any = true;
    recovery.truncated = true;
    return true;
}

/// A restart boundary. After an abandoned interval the reader is at the
/// next marker: an RST resynchronizes as usual; any other marker ends the
/// scan, so its remaining intervals stay abandoned.
fn restartBoundary(data: []const u8, br: *bitstream.BitReader, base: usize, prev_dc: *[3]i16, eob_run: *u32, expected_rst: *u8, recovery: *ScanRecovery, interval_start: *u64, layout: ?*const table_repair.Layout) Error!void {
    // Evidence of a damaged Huffman table stops the scan (owner,
    // 2026-11-28; section_watch.zig, table_repair.zig).
    if (!recovery.watch.stopped) {
        const failed = recovery.abandoned or recovery.truncated or eob_run.* != 0 or !table_repair.boundaryClean(br);
        if (try recovery.watch.atBoundary(data, base, layout, failed, interval_start.*, base + br.byte_pos, recovery.options.findings_sink)) stopScan(br, recovery);
    }
    if (recovery.watch.stopped or (recovery.abandoned and !(br.marker_seen and br.marker_byte >= 0xD0 and br.marker_byte <= 0xD7))) {
        // The scan's data has ended: its later intervals are not data, so
        // they are not judged either.
        recovery.watch.stopped = true;
        expected_rst.* = 0xD0 + ((expected_rst.* - 0xD0 + 1) & 0x07);
        return;
    }
    if (try handleRestart(br, base, prev_dc, eob_run, expected_rst, recovery)) {
        // The scan's data ended at another marker: its later intervals are
        // abandoned, not judged, and leave the band incomplete.
        recovery.abandoned = true;
        recovery.abandoned_any = true;
        recovery.truncated = true;
        recovery.watch.stopped = true;
        return;
    }
    recovery.truncated = false;
    recovery.abandoned = false;
    interval_start.* = base + br.byte_pos;
}

/// The rest of the scan is not decoded, and its band is unknown to later
/// refinements.
fn stopScan(br: *bitstream.BitReader, recovery: *ScanRecovery) void {
    br.skipToScanEnd();
    recovery.abandoned = true;
    recovery.abandoned_any = true;
    recovery.truncated = true;
    recovery.watch.stopped = true;
}

/// Record one recovery warning per damaged restart interval (or scan without
/// restarts), using libjpeg's premature-end diagnostic text.
pub inline fn emitInsufficientData(
    recovery: *ScanRecovery,
    byte_pos: usize,
) Error!void {
    if (!recovery.options.lenient) return error.BackendError;
    if (recovery.truncated) return;
    recovery.truncated = true;
    recovery.watch.fault();
    if (recovery.options.findings_sink) |s| {
        s.emit(.warn, .insufficient_data, @intCast(recovery.base + byte_pos), "Corrupt JPEG data: premature end of data segment") catch
            return error.OutOfMemory;
    }
}

pub fn decodeOneScan(
    data: []const u8,
    entropy_start: usize,
    frame: *const FrameInfo,
    dc_tables: *const [4]?huffman.HuffmanTable,
    ac_tables: *const [4]?huffman.HuffmanTable,
    coefs: *[3][]i16,
    blocks_w: *const [3]u32,
    blocks_h: *const [3]u32,
    max_h: u32,
    max_v: u32,
    scan: *const ScanInfo,
    restart_interval: u16,
    options: DecodeOptions,
    /// Set when a fault abandoned part of the scan, so its band is unknown
    /// to later refinements.
    abandoned: *bool,
) Error!usize {
    var recovery: ScanRecovery = .{ .options = options, .base = entropy_start };
    defer abandoned.* = recovery.abandoned_any;
    // The tables a damaged-table hypothesis can name (section_watch.zig): a
    // DC first scan reads DC tables, an AC scan its AC table, and a DC
    // refinement none.
    // A first scan also gets the repair search's layout of one interval;
    // a refinement none (its correction bits depend on earlier scans).
    var interval_start: u64 = entropy_start;
    var layout: table_repair.Layout = .{ .kind = if (scan.ss != 0) .ac_first else .dc_first, .n_blocks = 0, .mcus = restart_interval, .ss = scan.ss, .se = scan.se, .precision = frame.precision };
    for (scan.comp_indices[0..scan.num_components]) |ci| {
        const comp = frame.components[ci];
        const dc: u2 = @truncate(comp.dc_table);
        const ac: u2 = @truncate(comp.ac_table);
        if (scan.ss != 0) recovery.watch.use(.{ .class = .ac, .id = ac }) else if (scan.ah == 0) recovery.watch.use(.{ .class = .dc, .id = dc });
        if (scan.ah != 0) continue;
        // A non-interleaved scan's MCU is one block.
        const n: usize = if (scan.num_components > 1) @as(usize, comp.h_factor) * comp.v_factor else 1;
        for (0..n) |_| if (layout.n_blocks < layout.blocks.len) {
            layout.blocks[layout.n_blocks] = .{ .dc = dc, .ac = ac };
            layout.n_blocks += 1;
        };
    }
    var br = bitstream.BitReader.init(data[entropy_start..]);
    var prev_dc: [3]i16 = .{ 0, 0, 0 };
    var eob_run: u32 = 0;
    // RST handling state. T.81 §F.2.1.3: every `restart_interval` MCUs
    // (or blocks for single-component scans), the encoder emits an
    // RSTm marker (FF D0..D7), the decoder flushes the bit buffer to a
    // byte boundary, resets `prev_dc` (and our progressive `eob_run`),
    // and consumes the RST marker. RSTm cycles 0..7.
    var units_since_rst: u32 = 0;
    var expected_rst: u8 = 0xD0;

    // Two iteration shapes:
    //   - Multi-component (interleaved) scan: walk MCUs the same way
    //     baseline does, decoding (h_factor × v_factor) blocks per
    //     component per MCU. Per T.81 §G.1.1.1.1: only the DC scans
    //     are typically multi-component (Ss=0, Se=0).
    //   - Single-component scan: the more common case for AC scans.
    //     Walk all blocks of that component in row-major order
    //     (block-by-block, not MCU-by-MCU).
    if (scan.num_components > 1) {
        const mcu_cols: u32 = blocks_w[0] / @as(u32, frame.components[0].h_factor);
        const mcu_rows: u32 = blocks_h[0] / @as(u32, frame.components[0].v_factor);
        var my: u32 = 0;
        while (my < mcu_rows) : (my += 1) {
            var mx: u32 = 0;
            while (mx < mcu_cols) : (mx += 1) {
                if (restart_interval > 0 and units_since_rst == restart_interval) {
                    try restartBoundary(data, &br, entropy_start, &prev_dc, &eob_run, &expected_rst, &recovery, &interval_start, if (layout.n_blocks > 0) &layout else null);
                    units_since_rst = 0;
                }
                var ci: usize = 0;
                while (ci < scan.num_components) : (ci += 1) {
                    const comp_idx = scan.comp_indices[ci];
                    const comp = &frame.components[comp_idx];
                    const bh: u32 = @intCast(comp.h_factor);
                    const bv: u32 = @intCast(comp.v_factor);
                    var bv_i: u32 = 0;
                    while (bv_i < bv) : (bv_i += 1) {
                        var bh_i: u32 = 0;
                        while (bh_i < bh) : (bh_i += 1) {
                            const block_x: u32 = mx * bh + bh_i;
                            const block_y: u32 = my * bv + bv_i;
                            const off: usize = (@as(usize, block_y) *
                                @as(usize, blocks_w[comp_idx]) +
                                @as(usize, block_x)) * 64;
                            const block = coefs[comp_idx][off .. off + 64];
                            decodeProgressiveBlock(
                                &br,
                                comp,
                                dc_tables,
                                ac_tables,
                                &prev_dc,
                                &eob_run,
                                comp_idx,
                                block,
                                scan,
                                frame.precision,
                                &recovery,
                            ) catch |err| if (!try abandon(&recovery, &br, err)) return err;
                        }
                    }
                }
                units_since_rst += 1;
            }
        }
    } else {
        const comp_idx = scan.comp_indices[0];
        const comp = &frame.components[comp_idx];
        // T.81 §A.2.4: For single-component (Ns=1) scans, the iteration
        // bounds use the COMPONENT's own image-aligned block grid, NOT
        // the MCU-padded grid used by multi-component scans:
        //   xi = ceil(W * Hi / (8 * Hmax))
        //   yi = ceil(H * Vi / (8 * Vmax))
        // For 4:2:0 luma at 549×304: blocks_w[0]=70 (MCU-padded) but
        // single-component xi=69. Walking all 70 columns mis-syncs the
        // bitstream because the encoder only wrote 69 blocks per row in
        // this scan — the 70th column gets coefficient updates ONLY in
        // multi-component (DC interleaved) scans. Iteration: stride is
        // still `blocks_w[comp_idx]` (the buffer width), but the inner
        // loop bound is the per-spec component image extent.
        const W: u32 = frame.width;
        const H_full: u32 = frame.height;
        const xi: u32 = (W * @as(u32, comp.h_factor) + (8 * max_h) - 1) / (8 * max_h);
        const yi: u32 = (H_full * @as(u32, comp.v_factor) + (8 * max_v) - 1) / (8 * max_v);
        const bw: u32 = xi;
        const bh: u32 = yi;
        const stride: u32 = blocks_w[comp_idx];
        var by: u32 = 0;
        while (by < bh) : (by += 1) {
            var bx: u32 = 0;
            while (bx < bw) : (bx += 1) {
                if (restart_interval > 0 and units_since_rst == restart_interval) {
                    try restartBoundary(data, &br, entropy_start, &prev_dc, &eob_run, &expected_rst, &recovery, &interval_start, if (layout.n_blocks > 0) &layout else null);
                    units_since_rst = 0;
                }
                const off: usize = (@as(usize, by) * @as(usize, stride) +
                    @as(usize, bx)) * 64;
                const block = coefs[comp_idx][off .. off + 64];
                decodeProgressiveBlock(
                    &br,
                    comp,
                    dc_tables,
                    ac_tables,
                    &prev_dc,
                    &eob_run,
                    comp_idx,
                    block,
                    scan,
                    frame.precision,
                    &recovery,
                ) catch |err| if (!try abandon(&recovery, &br, err)) return err;
                units_since_rst += 1;
            }
        }
    }

    // Recovered truncation already has a warning; its unfinished EOB counter
    // is not proof of an overlong run. Completed geometry must consume both
    // the EOB run and every entropy bit except all-one byte padding.
    if (!recovery.truncated and eob_run != 0) {
        // Validate 2026-11-22: 74, at the scan end (the EOBRUN code's
        // position is not tracked), labeled as the scan end.
        if (options.findings_sink) |sink| try sink.emit(.fail, .entropy_decode_invalid, @intCast(entropy_start + br.byte_pos), "scan end: EOB run continues past the scan's last block");
        if (!options.lenient) return error.BackendError;
        // Tolerant decoding (owner, 2026-11-28) keeps going, but the run's
        // excess shows the scan's data is inconsistent somewhere before it:
        // the scan is abandoned like any other fault. Its band is unknown
        // to later refinements (not judged, rather than faults attributed
        // to undamaged scans), and its remaining bytes belong to this fault.
        recovery.watch.fault();
        br.abandonToMarker();
        recovery.abandoned_any = true;
        recovery.truncated = true;
    }
    if (!recovery.truncated) {
        _ = br.finishHuffmanSegment() catch |err| zero: {
            if (err == error.PaddingNotOnes) {
                if (options.findings_sink) |sink| try sink.emitExact(.fail, .entropy_padding_not_ones, entropy_start + br.padByteOffset(), "mixed Huffman pad bits before scan marker (T.81 F.1.2.3)");
            }
            if (err == error.InvalidEntropyBoundary) if (br.trailingBytesAfterPadding()) |t| {
                if (options.findings_sink) |sink| {
                    var buf: [96]u8 = undefined;
                    const detail = std.fmt.bufPrint(&buf, "{d} whole {s} after valid padding before marker 0x{X:0>2}", .{
                        t.count, if (t.count == 1) "byte" else "bytes", t.marker,
                    }) catch buf[0..0];
                    try sink.emitExact(.fail, .extraneous_bytes_before_marker, entropy_start + t.first, detail);
                }
            } else {
                // No marker before the data ends: the file ends after the scan.
                var probe = br;
                probe.seekToMarker();
                if (!probe.marker_seen and probe.byte_pos + 1 >= probe.data.len) {
                    // The end of the data is not a byte of the input, so this
                    // offset is not exact.
                    if (options.findings_sink) |sink| try sink.emit(.fail, .truncated_stream, entropy_start + br.data.len, "file ends after a progressive scan, with no marker");
                    // Tolerant decoding keeps the picture of the scans so far.
                    if (options.lenient) return entropy_start + br.data.len;
                    return error.TruncatedStream;
                }
            };
            if (err != error.PaddingZeroBits) {
                if (!options.lenient) return error.BackendError;
                // Tolerant decoding (owner, 2026-11-28): with the fault
                // recorded, resume at the next marker.
                if (err == error.InvalidEntropyBoundary and br.trailingBytesAfterPadding() == null) if (options.findings_sink) |sink| {
                    try sink.emit(.fail, .huffman_table_corrupt, @intCast(entropy_start + br.byte_pos), "invalid progressive Huffman entropy at scan end");
                };
                br.abandonToMarker();
                break :zero 0;
            }
            if (options.findings_sink) |sink| try sink.emitZeroPadding(entropy_start + br.padByteOffset(), br.padBitCount());
            br.seekToMarker();
            if (!br.marker_seen and options.lenient) {
                // Whole bytes between the zero padding and the marker are a
                // fault the known-defect note does not cover.
                const from = br.byte_pos;
                br.abandonToMarker();
                if (br.marker_seen and br.byte_pos > from) if (options.findings_sink) |sink| {
                    const n = br.byte_pos - from;
                    var buf: [96]u8 = undefined;
                    const detail = std.fmt.bufPrint(&buf, "{d} whole {s} after zero padding before marker 0x{X:0>2}", .{ n, if (n == 1) "byte" else "bytes", br.marker_byte }) catch buf[0..0];
                    try sink.emit(.fail, .extraneous_bytes_before_marker, @intCast(entropy_start + from), detail);
                };
            }
            break :zero 0;
        };
    } else br.seekToMarker();
    if (!br.marker_seen) {
        dbg("[prog:scan_end] no marker after scan: byte_pos={d} bits_valid={d}\n", .{ br.byte_pos, br.bits_valid });
        // Not exact: the end of the data is not a byte of the input.
        if (options.findings_sink) |sink| try sink.emit(.fail, .truncated_stream, entropy_start + br.data.len, "file ends after a progressive scan, with no marker");
        // Tolerant decoding keeps the picture of the scans so far.
        if (options.lenient) return entropy_start + br.data.len;
        return error.TruncatedStream;
    }
    if (br.marker_byte >= 0xd0 and br.marker_byte <= 0xd7) {
        if (options.findings_sink) |sink| try sink.emitExact(.fail, .restart_marker_unexpected, entropy_start + br.byte_pos, "restart marker after the final unit of the scan");
        return error.BackendError;
    }
    // Sparse damage the evidence did not stop the scan for (validate,
    // 2026-11-29): name the table when one edit explains it.
    if (options.lenient) try recovery.watch.atScanEnd(data, entropy_start, if (layout.n_blocks > 0) &layout else null, options.findings_sink);
    return entropy_start + br.byte_pos;
}
