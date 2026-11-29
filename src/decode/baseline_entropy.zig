//! Part of baseline.zig.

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
const thread_pool = @import("thread_pool.zig");
const jpeg_markers = @import("jpeg_markers.zig");
const builtin = @import("builtin");
const fail = @import("baseline.zig").fail;
const emitFinding = @import("baseline.zig").emitFinding;
const reportEntropyBoundary = @import("baseline.zig").reportEntropyBoundary;
const handleRstResync = @import("baseline.zig").handleRstResync;
const FrameInfo = @import("baseline.zig").FrameInfo;
const Error = @import("baseline.zig").Error;
const DecodeOptions = @import("baseline.zig").DecodeOptions;
const ScanSelection = @import("baseline_markers.zig").ScanSelection;
const LenientState = @import("baseline_block.zig").LenientState;
const table_repair = @import("table_repair.zig");
const decodeBlockCoefficients = @import("baseline_block.zig").decodeBlockCoefficients;

/// Decoder tables that segments between scans may redefine (T.81 §B.2.4).
pub const ScanTables = struct {
    quant: *[4]?[64]u16,
    dc: *[4]?huffman.HuffmanTable,
    ac: *[4]?huffman.HuffmanTable,
    restart_interval: *u32,
};

/// Frame-wide MCU geometry and the coefficient grid every scan writes into.
pub const CoefGrid = struct {
    channels: u8,
    max_h: u32,
    max_v: u32,
    mcu_cols: u32,
    mcu_rows: u32,
    blocks_w: [4]u32,
    coef_buf: [4][]i32,
};

const ScanEnd = struct {
    /// Bytes from the scan's entropy start to the 0xFF of the marker after it.
    consumed: usize,
    truncated: bool,
};

/// A restart-interval boundary. After an abandoned interval the reader is
/// at the next marker: an RST resynchronizes as usual; any other marker
/// ends the scan, so its remaining intervals stay abandoned (zero).
fn restartBoundary(data: []const u8, br: *bitstream.BitReader, base: usize, expected_rst: *u8, prev_dc: *[4]i32, mcus_since_rst: *u32, options: DecodeOptions, state: *LenientState, interval_start: *u64, layout: *const table_repair.Layout) Error!void {
    // Evidence of a damaged Huffman table stops the scan (owner,
    // 2026-11-28; section_watch.zig, table_repair.zig).
    if (!state.watch.stopped) {
        const failed = state.abandoned or state.truncation_seen or !table_repair.boundaryClean(br);
        if (try state.watch.atBoundary(data, base, layout, failed, interval_start.*, base + br.byte_pos, options.findings_sink)) stopScan(br, state);
    }
    if (state.watch.stopped or (state.abandoned and !(br.marker_seen and br.marker_byte >= 0xD0 and br.marker_byte <= 0xD7))) {
        // The scan's data has ended: its later intervals are not data, so
        // they are not judged either.
        state.watch.stopped = true;
        mcus_since_rst.* = 0;
        expected_rst.* = 0xD0 + ((expected_rst.* - 0xD0 + 1) & 0x07);
        return;
    }
    switch (try handleRstResync(br, base, expected_rst, prev_dc, mcus_since_rst, options, &state.truncation_seen)) {
        .next_interval => {
            state.abandoned = false;
            interval_start.* = base + br.byte_pos;
        },
        // The scan's data ended at another marker: its later intervals are
        // abandoned, and not judged.
        .data_ended => {
            state.abandoned = true;
            state.watch.stopped = true;
            mcus_since_rst.* = 0;
            expected_rst.* = 0xD0 + ((expected_rst.* - 0xD0 + 1) & 0x07);
        },
    }
}

/// The rest of the scan is not decoded: its blocks stay zero.
fn stopScan(br: *bitstream.BitReader, state: *LenientState) void {
    br.skipToScanEnd();
    state.abandoned = true;
    state.truncation_seen = false;
    state.watch.stopped = true;
}

/// Phase 1 for one sequential scan: Huffman-decode and dequantize each data
/// unit it codes into the frame-wide grid. T.81 §A.2.3: an interleaved scan
/// (Ns > 1) walks frame MCUs of Hi×Vi blocks per selected component. §A.2.2:
/// a non-interleaved scan walks only its component's ceil(X·Hi/(8·Hmax)) ×
/// ceil(Y·Vi/(8·Vmax)) blocks, one block per MCU, so restart intervals count
/// blocks. A single-component frame is always the non-interleaved case.
pub fn decodeScanEntropy(
    data: []const u8,
    base: usize,
    frame: *const FrameInfo,
    scan: ScanSelection,
    grid: CoefGrid,
    tables: ScanTables,
    options: DecodeOptions,
) Error!ScanEnd {
    var br = bitstream.BitReader.init(data[base..]);
    var prev_dc: [4]i32 = .{ 0, 0, 0, 0 };
    var mcus_since_rst: u32 = 0;
    var expected_rst: u8 = 0xD0;
    var lenient_state: LenientState = .{
        .lenient = options.lenient,
        .sink = options.findings_sink,
        .base = base,
    };
    const restart_interval = tables.restart_interval.*;
    // The tables a damaged-table hypothesis can name, and what one restart
    // interval codes, for the repair search (section_watch.zig).
    var interval_start: u64 = base;
    var layout: table_repair.Layout = .{ .kind = .sequential, .n_blocks = 0, .mcus = restart_interval, .precision = frame.precision };
    for (scan.comp[0..scan.count]) |ci| {
        const comp = frame.components[ci];
        const dc: u2 = @truncate(comp.dc_table);
        const ac: u2 = @truncate(comp.ac_table);
        lenient_state.watch.use(.{ .class = .dc, .id = dc });
        lenient_state.watch.use(.{ .class = .ac, .id = ac });
        // A non-interleaved scan's MCU is one block.
        const n: usize = if (scan.count > 1) @as(usize, comp.h_factor) * comp.v_factor else 1;
        for (0..n) |_| if (layout.n_blocks < layout.blocks.len) {
            layout.blocks[layout.n_blocks] = .{ .dc = dc, .ac = ac };
            layout.n_blocks += 1;
        };
    }

    if (scan.count > 1) {
        var mcu_y: u32 = 0;
        while (mcu_y < grid.mcu_rows) : (mcu_y += 1) {
            var mcu_x: u32 = 0;
            while (mcu_x < grid.mcu_cols) : (mcu_x += 1) {
                if (restart_interval > 0 and mcus_since_rst == restart_interval) {
                    try restartBoundary(data, &br, base, &expected_rst, &prev_dc, &mcus_since_rst, options, &lenient_state, &interval_start, &layout);
                }
                for (scan.comp[0..scan.count]) |ci| {
                    const comp = &frame.components[ci];
                    const blocks_v_per_mcu: u32 = @intCast(comp.v_factor);
                    const blocks_h_per_mcu: u32 = @intCast(comp.h_factor);
                    var block_v: u32 = 0;
                    while (block_v < blocks_v_per_mcu) : (block_v += 1) {
                        var block_h: u32 = 0;
                        while (block_h < blocks_h_per_mcu) : (block_h += 1) {
                            const block_idx_x: u32 = mcu_x * blocks_h_per_mcu + block_h;
                            const block_idx_y: u32 = mcu_y * blocks_v_per_mcu + block_v;
                            const linear: usize = (@as(usize, block_idx_y) * @as(usize, grid.blocks_w[ci]) + @as(usize, block_idx_x)) * 64;
                            try decodeBlockCoefficients(&br, ci, comp, tables.dc, tables.ac, tables.quant,
                                &prev_dc, grid.coef_buf[ci][linear..][0..64], frame.precision, &lenient_state);
                        }
                    }
                }
                mcus_since_rst += 1;
            }
        }
    } else {
        const ci = scan.comp[0];
        const comp = &frame.components[ci];
        // A single-component frame ignores its declared factors (max_h = max_v = 1).
        const hc: u32 = if (grid.channels == 1) 1 else @intCast(comp.h_factor);
        const vc: u32 = if (grid.channels == 1) 1 else @intCast(comp.v_factor);
        const xi: u32 = (frame.width * hc + 8 * grid.max_h - 1) / (8 * grid.max_h);
        const yi: u32 = (frame.height * vc + 8 * grid.max_v - 1) / (8 * grid.max_v);
        var by: u32 = 0;
        while (by < yi) : (by += 1) {
            var bx: u32 = 0;
            while (bx < xi) : (bx += 1) {
                if (restart_interval > 0 and mcus_since_rst == restart_interval) {
                    try restartBoundary(data, &br, base, &expected_rst, &prev_dc, &mcus_since_rst, options, &lenient_state, &interval_start, &layout);
                }
                const linear: usize = (@as(usize, by) * @as(usize, grid.blocks_w[ci]) + @as(usize, bx)) * 64;
                try decodeBlockCoefficients(&br, ci, comp, tables.dc, tables.ac, tables.quant,
                    &prev_dc, grid.coef_buf[ci][linear..][0..64], frame.precision, &lenient_state);
                mcus_since_rst += 1;
            }
        }
    }

    // Account for every entropy bit before handing the marker back. Recovered
    // truncation already has an insufficient_data finding in the legacy API.
    // An abandoned interval already left the reader at the marker.
    if (!lenient_state.truncation_seen and !lenient_state.abandoned) {
        const marker = br.finishHuffmanSegment() catch |err| recovered: {
            // Whole bytes after valid padding are FAIL 8 (reportEntropyBoundary).
            try reportEntropyBoundary(&br, err, base, options, "invalid Huffman entropy or padding at end of scan");
            // Every decode accepts the known all-zero pad pattern when a
            // marker follows it.
            if (err == error.PaddingZeroBits) {
                br.seekToMarker();
                if (br.marker_seen) break :recovered br.marker_byte;
            }
            // Tolerant decoding keeps going: the fault is recorded above, and
            // decoding resumes at the next marker (owner, 2026-11-28).
            if (options.lenient) {
                const skipped_from = br.byte_pos;
                br.abandonToMarker();
                // Whole bytes between all-zero padding and the marker are a
                // fault the known-defect note does not cover: report them.
                if (err == error.PaddingZeroBits and br.marker_seen and br.byte_pos > skipped_from) {
                    const n = br.byte_pos - skipped_from;
                    var buf: [96]u8 = undefined;
                    const detail = std.fmt.bufPrint(&buf, "{d} whole {s} after zero padding before marker 0x{X:0>2}", .{ n, if (n == 1) "byte" else "bytes", br.marker_byte }) catch buf[0..0];
                    try emitFinding(options, .fail, .extraneous_bytes_before_marker, base + skipped_from, detail);
                }
                if (br.marker_seen) break :recovered br.marker_byte;
                // The data ends after the scan's last MCU, with no marker:
                // the file is truncated. Keep the picture, as on a recovered
                // truncation (later components stay zero). The end of the
                // data is not a byte of the input, so the offset is not exact.
                if (options.findings_sink) |s| try s.emit(.fail, .truncated_stream, data.len, "file ends after a sequential scan, with no marker");
                return .{ .consumed = br.byte_pos, .truncated = true };
            }
            return fail("scan_entropy_boundary", error.BackendError);
        };
        // T.81 §B.2.1: a restart marker follows every entropy-coded segment except the last.
        if (marker >= 0xD0 and marker <= 0xD7) {
            try emitFinding(options, .fail, .restart_marker_unexpected, base + br.byte_pos,
                "restart marker after the final MCU of the scan");
            return fail("rst_after_final_mcu", error.BackendError);
        }
    }
    // Sparse damage the evidence did not stop the scan for (validate,
    // 2026-11-29): name the table when one edit explains it.
    if (options.lenient) try lenient_state.watch.atScanEnd(data, base, &layout, options.findings_sink);
    return .{ .consumed = br.byte_pos, .truncated = lenient_state.truncation_seen };
}
