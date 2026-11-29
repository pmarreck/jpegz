//! Sequential arithmetic decoding (SOF9): DAC parsing, the scan and its blocks.

const std = @import("std");
const segment_mod = @import("segment.zig");
const Allocator = std.mem.Allocator;
const errors = @import("../core/errors.zig");
const types = @import("../core/types.zig");
const scan_fault = @import("scan_fault.zig");
const skip = @import("progressive_skip.zig");
const arith_coder = @import("arith_coder.zig");
const baseline = @import("baseline.zig");
const progressive = @import("progressive.zig");
const findings_mod = @import("findings.zig");
const Error = @import("arith_decode.zig").Error;
const DecodeOptions = @import("arith_decode.zig").DecodeOptions;
const reportFault = @import("arith_decode.zig").reportFault;
const finishSegment = @import("arith_decode.zig").finishSegment;

/// SOF9 sequential arithmetic baseline. Marker walk → SOS → MCU loop
/// (Q-coder entropy decode → dequant → IDCT) → assemble.
pub fn decodeArithBaseline(
    allocator: Allocator,
    data: []const u8,
    options: DecodeOptions,
) Error!types.Image {
    const sink = options.findings_sink;
    var pos: usize = 2;
    var frame: ?baseline.FrameInfo = null;
    var quant_tables: [4]?[64]u16 = .{ null, null, null, null };
    var restart_interval: u32 = 0;
    // DAC defaults — `arith_coder.ScanState.init` will reapply them
    // if no DAC segment is seen. We collect any DAC overrides here.
    var dac_dc_L: [4]u8 = .{ 0, 0, 0, 0 };
    var dac_dc_U: [4]u8 = .{ 1, 1, 1, 1 };
    var dac_ac_K: [4]u8 = .{ 5, 5, 5, 5 };
    // Tolerant decoding skipped the scan (an invalid header).
    var skipped = false;

    // SOS-component table assignments (DC/AC table per component in
    // SOS order). Stored on the FrameInfo for the entropy loop to read.

    while (pos + 1 < data.len) {
        const skip_start = pos;
        pos = segment_mod.skipExtraneous(data, pos);
        if (pos > skip_start) {
            if (sink) |s| {
                var buf: [96]u8 = undefined;
                const next_marker: u8 = if (pos + 1 < data.len) data[pos + 1] else 0;
                const detail = std.fmt.bufPrint(&buf, "Corrupt JPEG data: {d} extraneous bytes before marker 0x{x:0>2}", .{ pos - skip_start, next_marker }) catch buf[0..0];
                s.emit(.warn, .extraneous_bytes_before_marker, @intCast(skip_start), detail) catch return error.OutOfMemory;
            }
        }
        if (pos + 1 >= data.len) return error.TruncatedStream;
        while (pos + 1 < data.len and data[pos + 1] == 0xFF) pos += 1;
        if (pos + 1 >= data.len) return error.TruncatedStream;
        const marker = data[pos + 1];
        if (marker == 0x00) {
            pos += 1;
            continue;
        }
        pos += 2;
        switch (marker) {
            0xD9 => {
                if (skipped) return skippedFrame(allocator, data, pos, options, &frame.?, &quant_tables, &dac_dc_L, &dac_dc_U, &dac_ac_K, restart_interval);
                return error.TruncatedStream;
            },
            0xC9 => { // SOF9
                frame = try baseline.parseSof(data, pos);
                if (frame.?.precision != 8) return error.NotImplemented;
                if (frame.?.num_components != 1 and frame.?.num_components != 3)
                    return error.NotImplemented;
                pos += baseline.parseSegmentLength(data, pos);
            },
            0xC0...0xC3, 0xC5...0xC7, 0xCA, 0xCB => return error.NotImplemented,
            0xDB => { // DQT
                try baseline.parseDqt(data, pos, &quant_tables);
                pos += baseline.parseSegmentLength(data, pos);
            },
            0xCC => { // DAC — Define Arithmetic Conditioning (T.81 §B.2.4.3)
                try parseDac(data, pos, &dac_dc_L, &dac_dc_U, &dac_ac_K, options);
                pos += baseline.parseSegmentLength(data, pos);
            },
            0xDD => { // DRI
                const seg_len = baseline.parseSegmentLength(data, pos);
                if (seg_len < 4 or pos + seg_len > data.len) return error.TruncatedStream;
                restart_interval = (@as(u32, data[pos + 2]) << 8) | data[pos + 3];
                pos += seg_len;
            },
            0xDA => { // SOS
                if (frame == null) return error.InvalidMarker;
                const scan = baseline.parseSos(data, pos, &frame.?) catch |err| {
                    // Tolerant decoding records the header fault and keeps
                    // going past the scan (owner, 2026-11-28), as the
                    // Huffman paths do.
                    if (err == error.InvalidMarker and options.lenient) {
                        if (scan_fault.diagnose(data, pos, &frame.?, .sequential)) |fault| {
                            try scan_fault.emit(options.findings_sink, &fault);
                            skipped = true;
                            pos = skip.entropyEnd(data, skip.headerEnd(data, pos));
                            continue;
                        }
                    }
                    return err;
                };
                // The SOF9 path decodes one interleaved scan; split-component frames stay out of scope.
                if (scan.count != frame.?.num_components) return error.InvalidMarker;
                const sos_at = pos - 2;
                pos += baseline.parseSegmentLength(data, pos);
                return try decodeScanSof9(
                    allocator,
                    data[pos..],
                    pos,
                    sos_at,
                    options,
                    &frame.?,
                    &quant_tables,
                    &dac_dc_L,
                    &dac_dc_U,
                    &dac_ac_K,
                    restart_interval,
                    false,
                );
            },
            0x01, 0xD0...0xD7 => continue,
            else => pos += baseline.parseSegmentLength(data, pos),
        }
    }
    // The data ended after a skipped scan, as at EOI above.
    if (skipped) return skippedFrame(allocator, data, pos, options, &frame.?, &quant_tables, &dac_dc_L, &dac_dc_U, &dac_ac_K, restart_interval);
    return error.TruncatedStream;
}

/// The picture of a frame whose scan tolerant decoding skipped: its
/// coefficients stay zero. (The frame exists: a scan is only skipped after
/// its SOF.)
fn skippedFrame(allocator: Allocator, data: []const u8, pos: usize, options: DecodeOptions, frame: *const baseline.FrameInfo, quant_tables: *const [4]?[64]u16, dac_dc_L: *const [4]u8, dac_dc_U: *const [4]u8, dac_ac_K: *const [4]u8, restart_interval: u32) Error!types.Image {
    return decodeScanSof9(allocator, data[pos..], pos, pos, options, frame, quant_tables, dac_dc_L, dac_dc_U, dac_ac_K, restart_interval, true);
}

/// Parse a DAC segment (T.81 §B.2.4.3). Each conditioning entry: one
/// byte `Tc:Tb` (Tc = 0 DC / 1 AC, Tb = table index 0..3) followed by
/// one byte `Cs`. For DC: Cs is packed as `(U << 4) | L`. For AC: Cs
/// is Kx directly.
pub fn parseDac(
    data: []const u8,
    pos: usize,
    dc_L: *[4]u8,
    dc_U: *[4]u8,
    ac_K: *[4]u8,
    options: DecodeOptions,
) Error!void {
    const seg_len = baseline.parseSegmentLength(data, pos);
    if (seg_len < 4 or pos + seg_len > data.len) return error.TruncatedStream;
    var reported = false;
    var i: usize = 2;
    while (i + 1 < seg_len) : (i += 2) {
        const tc_tb = data[pos + i];
        const cs = data[pos + i + 1];
        const tc: u8 = tc_tb >> 4;
        const tb: u8 = tc_tb & 0x0F;
        if (tb >= 4 or tc > 1) {
            if (!options.lenient) return error.InvalidMarker;
            // Tolerant decoding (owner, 2026-11-28): no valid scan can
            // name this destination, so the entry is recorded (the first
            // in the segment, as validation's marker walk does) and
            // ignored, and the rest of the segment still applies.
            if (!reported) if (options.findings_sink) |s| {
                try s.emitExact(.fail, .arithmetic_table_corrupt, pos + i, "DAC Tc must be 0 or 1 and Tb must be 0..3");
            };
            reported = true;
            continue;
        }
        if (tc == 0) {
            dc_L[tb] = cs & 0x0F;
            dc_U[tb] = cs >> 4;
        } else {
            ac_K[tb] = cs;
        }
    }
}

/// SOF9 entropy + Phase 2/3 assemble. Mirrors `baseline.decodeScan`'s
/// shape but with arithmetic entropy in place of Huffman.
fn decodeScanSof9(
    allocator: Allocator,
    data: []const u8,
    base: usize,
    sos_at: usize,
    options: DecodeOptions,
    frame: *const baseline.FrameInfo,
    quant_tables: *const [4]?[64]u16,
    dac_dc_L: *const [4]u8,
    dac_dc_U: *const [4]u8,
    dac_ac_K: *const [4]u8,
    restart_interval: u32,
    skipped: bool,
) Error!types.Image {
    const channels: u8 = frame.num_components;
    const width: u32 = frame.width;
    const height: u32 = frame.height;

    // MCU geometry: same rules as Huffman baseline (T.81 §A.2). For
    // non-interleaved scans (channels==1) the MCU is one block regardless
    // of declared sampling factors.
    var max_h: u32 = 1;
    var max_v: u32 = 1;
    if (channels > 1) {
        var i: usize = 0;
        while (i < channels) : (i += 1) {
            const c = &frame.components[i];
            if (@as(u32, c.h_factor) > max_h) max_h = @intCast(c.h_factor);
            if (@as(u32, c.v_factor) > max_v) max_v = @intCast(c.v_factor);
        }
    }
    const mcu_pixel_w: u32 = max_h * 8;
    const mcu_pixel_h: u32 = max_v * 8;
    const mcu_cols: u32 = (width + mcu_pixel_w - 1) / mcu_pixel_w;
    const mcu_rows: u32 = (height + mcu_pixel_h - 1) / mcu_pixel_h;

    var plane_w: [3]u32 = .{ 0, 0, 0 };
    var plane_h: [3]u32 = .{ 0, 0, 0 };
    var blocks_w: [3]u32 = .{ 0, 0, 0 };
    var blocks_h: [3]u32 = .{ 0, 0, 0 };
    {
        var i: usize = 0;
        while (i < channels) : (i += 1) {
            const eff_h: u32 = if (channels == 1) 1 else @as(u32, frame.components[i].h_factor);
            const eff_v: u32 = if (channels == 1) 1 else @as(u32, frame.components[i].v_factor);
            plane_w[i] = mcu_cols * eff_h * 8;
            plane_h[i] = mcu_rows * eff_v * 8;
            blocks_w[i] = mcu_cols * eff_h;
            blocks_h[i] = mcu_rows * eff_v;
        }
    }

    // Each cleanup is armed before its first allocation, so a refusal
    // partway through a loop frees what that loop already allocated.
    var planes: [3][]u8 = .{ &.{}, &.{}, &.{} };
    errdefer {
        var j: usize = 0;
        while (j < channels) : (j += 1) {
            if (planes[j].len > 0) allocator.free(planes[j]);
        }
    }
    {
        var i: usize = 0;
        while (i < channels) : (i += 1) {
            planes[i] = try allocator.alloc(u8, plane_w[i] * plane_h[i]);
        }
    }

    var coef_buf: [3][]i32 = .{ &.{}, &.{}, &.{} };
    defer {
        var j: usize = 0;
        while (j < channels) : (j += 1) {
            if (coef_buf[j].len > 0) allocator.free(coef_buf[j]);
        }
    }
    {
        var i: usize = 0;
        while (i < channels) : (i += 1) {
            const total_blocks: usize = @as(usize, blocks_w[i]) * @as(usize, blocks_h[i]);
            coef_buf[i] = try allocator.alloc(i32, total_blocks * 64);
            @memset(coef_buf[i], 0);
        }
    }

    // A scan tolerant decoding skipped (its header names no valid table
    // destination) codes nothing: its coefficients stay zero.
    if (!skipped) {
        // ── Phase 1: arithmetic entropy decode → coef_buf ─────────
        var state = arith_coder.ScanState.init(data);
        // Apply DAC conditioning (defaults already set inside ScanState.init).
        state.arith_dc_L = dac_dc_L.*;
        state.arith_dc_U = dac_dc_U.*;
        state.arith_ac_K = dac_ac_K.*;

        var mcus_since_rst: u32 = 0;
        var expected_rst: u8 = 0xD0;
        var interval_start: usize = if (restart_interval > 0) base else sos_at;
        // Tolerant decoding: after a fault (reported) the rest of its interval,
        // or without restarts the rest of the scan, is abandoned, and decoding
        // resumes after the next RST; no RST where one belongs ends the scan's
        // data. Abandoned blocks keep zero coefficients.
        var abandoned = false;
        var ended = false;
        var mcu_y: u32 = 0;
        mcus: while (mcu_y < mcu_rows) : (mcu_y += 1) {
            var mcu_x: u32 = 0;
            while (mcu_x < mcu_cols) : (mcu_x += 1) {
                // RST handling (T.81 §F.2.4.2). On RST boundary: reset stats
                // + DC predictors + Q-coder over remaining bytes; advance past
                // the marker byte (Q-coder already consumed the marker into
                // `marker_byte`, leaving pos *past* it).
                if (restart_interval > 0 and mcus_since_rst == restart_interval) {
                    const seg = try finishSegment(&state.qcoder, base, .interval, &expected_rst, options, abandoned);
                    if (seg.ended) {
                        ended = true;
                        break :mcus;
                    }
                    interval_start = seg.at + 2;
                    state.resetForRestart();
                    mcus_since_rst = 0;
                    abandoned = false;
                }

                var ci: usize = 0;
                mcu: while (!abandoned and ci < channels) : (ci += 1) {
                    const comp = &frame.components[ci];
                    const blocks_v_per_mcu: u32 = if (channels == 1) 1 else @intCast(comp.v_factor);
                    const blocks_h_per_mcu: u32 = if (channels == 1) 1 else @intCast(comp.h_factor);
                    var block_v: u32 = 0;
                    while (block_v < blocks_v_per_mcu) : (block_v += 1) {
                        var block_h: u32 = 0;
                        while (block_h < blocks_h_per_mcu) : (block_h += 1) {
                            const block_idx_x: u32 = mcu_x * blocks_h_per_mcu + block_h;
                            const block_idx_y: u32 = mcu_y * blocks_v_per_mcu + block_v;
                            const linear: usize = (@as(usize, block_idx_y) * @as(usize, blocks_w[ci]) + @as(usize, block_idx_x)) * 64;
                            const out_slot: *[64]i32 = coef_buf[ci][linear..][0..64];
                            decodeBlockSof9(&state, ci, comp, quant_tables, out_slot) catch |err| {
                                if (err == error.BackendError) try reportFault(&state, interval_start, restart_interval > 0, options);
                                if (!options.lenient or err != error.BackendError) return err;
                                abandoned = true;
                                break :mcu;
                            };
                        }
                    }
                }
                mcus_since_rst += 1;
            }
        }

        if (!ended) _ = try finishSegment(&state.qcoder, base, .scan_end, &expected_rst, options, abandoned);
    }

    // ── Phase 2: IDCT each block into its component plane ─────
    {
        var ci: usize = 0;
        while (ci < channels) : (ci += 1) {
            var by: u32 = 0;
            while (by < blocks_h[ci]) : (by += 1) {
                var bx: u32 = 0;
                while (bx < blocks_w[ci]) : (bx += 1) {
                    const linear: usize = (@as(usize, by) * @as(usize, blocks_w[ci]) + @as(usize, bx)) * 64;
                    const slot: *const [64]i32 = coef_buf[ci][linear..][0..64];
                    baseline.transformBlockToPlane(slot, planes[ci], plane_w[ci], bx * 8, by * 8);
                }
            }
        }
    }

    // ── Phase 3: chroma upsample + color convert via baseline ──
    return baseline.assembleOutput(allocator, frame, channels, width, height, max_h, max_v, plane_w, plane_h, &planes, null);
}

/// Decode one 8×8 block worth of arithmetic-coded coefficients —
/// DC + 63 ACs — and write them into `out` in natural (un-zig-zagged)
/// row-major order, dequantized. Mirrors `baseline.decodeBlockCoefficients`'s
/// post-condition so the Phase 2 IDCT consumes both shapes identically.
fn decodeBlockSof9(
    state: *arith_coder.ScanState,
    ci: usize,
    comp: *const baseline.ComponentInfo,
    quant_tables: *const [4]?[64]u16,
    out: *[64]i32,
) Error!void {
    const qt = quant_tables[comp.qt_index] orelse return error.InvalidMarker;
    // zz: zig-zag indexed coefficient buffer. AC decoder writes to zz[k]
    // (k = zig-zag index). DC goes at zz[0].
    var zz: [64]i32 = .{0} ** 64;
    const dc_i16: i16 = arith_coder.decodeDcSof9(state, ci, comp.dc_table) catch |e| switch (e) {
        error.BackendError, error.TruncatedStream, error.InvalidMarker => return error.BackendError,
    };
    zz[0] = dc_i16;
    arith_coder.decodeAcSof9(state, comp.ac_table, &zz) catch |e| switch (e) {
        error.BackendError, error.TruncatedStream, error.InvalidMarker => return error.BackendError,
    };
    // Dequantize in zig-zag space, un-zig-zag into natural order.
    var n: usize = 0;
    while (n < 64) : (n += 1) {
        out[baseline.ZIGZAG[n]] = zz[n] * @as(i32, qt[n]);
    }
}
