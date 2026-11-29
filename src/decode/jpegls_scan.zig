//! JPEG-LS (T.87) scan decoding: the entropy faults a scan can hit, the
//! per-scan report, restart handling, coding-state setup, and the regular and
//! run-mode decoders for non-interleaved and line-interleaved scans.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const errors = @import("../core/errors.zig");
const types = @import("../core/types.zig");
const codec = @import("jpegls_codec.zig");
const bitstream = @import("jpegls_bitstream");
const findings_mod = @import("findings.zig");
const Error = errors.DecodeError;
const jls_markers = @import("jpegls_markers.zig");
const Derivation = jls_markers.Derivation;
const FrameInfo = jls_markers.FrameInfo;
const PlaneDims = jls_markers.PlaneDims;
const PresetParams = jls_markers.PresetParams;
const ScanInfo = jls_markers.ScanInfo;
const maxFactors = jls_markers.maxFactors;
const planeDims = jls_markers.planeDims;

/// Entropy faults a scan decoder can hit. `decodeWithOptions` turns each
/// into a FAIL finding (validate rulings 2026-11-21) via the exhaustive
/// `faultFinding` and returns `BackendError`; decoding stops there.
pub const ScanFault = error{ GolombCodeInvalid, RunModeInvalid, RestartMissing, RestartUnexpected };
pub const ScanError = Error || ScanFault;

pub fn faultFinding(fault: ScanFault) struct { code: errors.FindingCode, detail: []const u8 } {
    return switch (fault) {
        error.GolombCodeInvalid => .{ .code = .jpegls_golomb_code_invalid, .detail = "Golomb code with a unary prefix longer than LIMIT - qbpp - 1 (T.87 A.5.3)" },
        error.RunModeInvalid => .{ .code = .jpegls_invalid_run_mode, .detail = "run segment extends past the end of the line (T.87 A.7)" },
        error.RestartMissing => .{ .code = .restart_marker_missing, .detail = "no RSTm marker at a restart-interval boundary" },
        error.RestartUnexpected => .{ .code = .restart_marker_unexpected, .detail = "RSTm out of the modulo-8 sequence at a restart-interval boundary" },
    };
}

/// The fault half of a scan error, or null for an ordinary decode error.
pub fn asFault(err: ScanError) ?ScanFault {
    return switch (err) {
        error.GolombCodeInvalid, error.RunModeInvalid, error.RestartMissing, error.RestartUnexpected => |fault| fault,
        else => null,
    };
}

/// What a scan decoder leaves for its caller: where a fault points, and
/// whether reads ran past the entropy data (zero bits supplied).
pub const ScanReport = struct {
    fault_at: usize = 0,
    starved: bool = false,
    exhausted: bool = false,
    /// Offset of the marker's FF and the marker byte, when reads stopped at one.
    marker_at: ?usize = null,
    marker_byte: u8 = 0,
    /// Where interval and scan-end findings go, and the offset of the
    /// scan's entropy data in the input.
    sink: ?*findings_mod.FindingsSink = null,
    base: usize = 0,

    /// T.87 A.1 at the end of a restart interval or scan: report nonzero
    /// padding (123, FAIL) and whole leftover bytes (8, emitted as the T.81
    /// path emits it; validate rulings 2026-11-22). A segment whose reads
    /// ran out of data ends `.ok` here and is reported as truncation.
    pub fn checkEnd(self: *const ScanReport, br: *const bitstream.BitReader, comptime where: enum { interval, scan_end }) Error!void {
        const s = self.sink orelse return;
        switch (br.segmentEnd()) {
            .ok => {},
            .padding => |pad| {
                var buf: [64]u8 = undefined;
                const detail = std.fmt.bufPrint(&buf, "{d} padding bit(s) not zero (T.87 A.1)", .{pad.bits}) catch buf[0..0];
                s.emitExact(.fail, .jpegls_padding_not_zeros, @intCast(self.base + pad.offset), detail) catch return error.OutOfMemory;
            },
            .leftover => |at| s.emitExact(.warn, .extraneous_bytes_before_marker, @intCast(self.base + at),
                if (where == .interval) "jpegls_interval" else "jpegls_scan_end") catch return error.OutOfMemory,
        }
    }

    pub fn capture(self: *ScanReport, br: *const bitstream.BitReader) void {
        self.fault_at = br.faultOffset();
        self.starved = br.starved;
        self.exhausted = br.exhausted;
        if (br.marker_seen) {
            self.marker_at = br.pos - 1;
            self.marker_byte = br.marker_byte;
        }
    }
};

const native_endian = builtin.cpu.arch.endian();

/// At a restart-interval boundary: consume RSTm and reset the coding state
/// as at the start of the scan (contexts, run index). Callers zero their
/// line buffers, so the first line after the marker sees zero neighbors,
/// as CharLS's decoder does.
pub fn restartAt(state: *codec.ScanState, br: *bitstream.BitReader, P: u8, scan: *const ScanInfo, preset: PresetParams, rst_index: *u3) ScanError!void {
    try br.skipToRestart(0xD0 + @as(u8, rst_index.*));
    rst_index.* +%= 1;
    initScanState(state, P, scan.NEAR, preset, scan.derivation);
}

/// True at the first line of every restart interval after the first.
pub fn restartDue(scan: *const ScanInfo, y: u32) bool {
    return scan.restart_interval != 0 and y != 0 and y % scan.restart_interval == 0;
}

pub fn emptyImage(allocator: Allocator, P: u8) Error!types.Image {
    return .{
        .pixels = try allocator.alloc(u8, 0),
        .width = 0,
        .height = 0,
        .channels = 0,
        .bits_per_sample = P,
        .source_color_space = .grayscale,
        .layout = .grayscale,
    };
}

pub fn initScanState(state: *codec.ScanState, P: u8, near: u32, preset: PresetParams, derivation: Derivation) void {
    const bit_max: u32 = (@as(u32, 1) << @intCast(P)) - 1;
    const maxval: u32 = if (preset.MAXVAL != 0) preset.MAXVAL else bit_max;
    state.resetMaxval(if (derivation == .spec) maxval else bit_max, near);
    if (state.MAXVAL != maxval) {
        // CharLS derivation: the default thresholds still follow the LSE
        // MAXVAL; only RANGE, qbpp, bpp, LIMIT and the clamp use 2^P - 1.
        state.MAXVAL = maxval;
        state.setDefaultThresholds();
        state.MAXVAL = bit_max;
    }
    if (preset.T1 != 0) state.T1 = preset.T1;
    if (preset.T2 != 0) state.T2 = preset.T2;
    if (preset.T3 != 0) state.T3 = preset.T3;
    if (preset.RESET != 0) state.RESET = preset.RESET;
}

/// An LSE ID 1 MAXVAL other than 2^P - 1: T.87 A.2.1 then derives
/// RANGE, qbpp, bpp and LIMIT from it, which CharLS 3.0 does not.
pub fn customMaxval(preset: PresetParams, P: u8) bool {
    return preset.MAXVAL != 0 and preset.MAXVAL != (@as(u32, 1) << @intCast(P)) - 1;
}

/// Decode a 1-component JPEG-LS scan (8 or 16-bit precision).
/// Entropy-decodes every sample via regular or run mode and emits a
/// raster-order pixel buffer. T.87 §A; mirrors charls'
/// `jls_codec::do_line` / `do_run_mode` for the single-component path.
///
/// Output convention matches the rest of jpegz: P ≤ 8 → `[]u8`,
/// otherwise `[]u8` aliasing host-endian `[]u16` (caller reinterprets
/// via `image.pixelsU16()`).
pub fn decodeScanMono(
    allocator: Allocator,
    data: []const u8,
    frame: *const FrameInfo,
    scan: *const ScanInfo,
    preset: *const PresetParams,
    report: *ScanReport,
) ScanError!types.Image {
    const W: u32 = frame.width;
    const H: u32 = frame.height;
    const P: u8 = frame.P;
    const bytes_per_sample: usize = if (P <= 8) 1 else 2;

    var state: codec.ScanState = undefined;
    initScanState(&state, P, scan.NEAR, preset.*, scan.derivation);

    var br = bitstream.BitReader.init(data);
    defer report.capture(&br);
    const pixels = try allocator.alloc(u8, @as(usize, W) * @as(usize, H) * bytes_per_sample);
    errdefer allocator.free(pixels);

    // Two scan-lines buffered so we can access Rb/Rc/Rd from the
    // previous line. T.87 §A.1.2 boundary rule: samples outside the
    // image are 0; at start-of-line, Ra ← Rb.
    const cur_line = try allocator.alloc(i32, @as(usize, W) + 2);
    defer allocator.free(cur_line);
    const prev_line = try allocator.alloc(i32, @as(usize, W) + 2);
    defer allocator.free(prev_line);
    @memset(prev_line, 0);

    var rst_index: u3 = 0;
    var y: u32 = 0;
    while (y < H) : (y += 1) {
        if (restartDue(scan, y)) {
            try report.checkEnd(&br, .interval);
            try restartAt(&state, &br, P, scan, preset.*, &rst_index);
            @memset(prev_line, 0);
        }
        @memset(cur_line, 0);
        // T.87 §A.1.2: at start of line, Ra is set to the prior
        // line's value at column 0. We store at index 1 (index 0
        // is the left-of-image sentinel, kept 0).
        cur_line[0] = prev_line[1];

        var x: u32 = 0;
        while (x < W) {
            // Neighbors in our 1-indexed line buffer:
            //   Ra = cur_line[x]      (just-decoded; at x=0 = Rb)
            //   Rb = prev_line[x+1]
            //   Rc = prev_line[x]
            //   Rd = prev_line[x+2]   (replicates Rb at right edge)
            const ra: i32 = cur_line[x];
            const rb: i32 = prev_line[x + 1];
            const rc: i32 = prev_line[x];
            const rd: i32 = if (x + 1 < W) prev_line[x + 2] else rb;

            const t1: i32 = @intCast(state.T1);
            const t2: i32 = @intCast(state.T2);
            const t3: i32 = @intCast(state.T3);
            const near_i: i32 = @intCast(state.NEAR);
            const q1 = codec.quantize(rd - rb, t1, t2, t3, near_i);
            const q2 = codec.quantize(rb - rc, t1, t2, t3, near_i);
            const q3 = codec.quantize(rc - ra, t1, t2, t3, near_i);

            const ctx = codec.computeContextIndex(q1, q2, q3);
            if (ctx.q == 0) {
                const consumed = try decodeRun(&state, &br, 0, ra, cur_line, prev_line, x, W);
                x += consumed;
            } else {
                const c_correction: i32 = @as(i32, state.contexts[0][ctx.q].C);
                var px = codec.predictMed(ra, rb, rc);
                px += codec.applySign(c_correction, ctx.sign);
                if (px < 0) px = 0 else if (px > @as(i32, @intCast(state.MAXVAL))) px = @intCast(state.MAXVAL);

                const k = codec.computeK(
                    state.contexts[0][ctx.q].N,
                    state.contexts[0][ctx.q].A,
                );
                const merrval = try codec.decodeGolombRice(&br, k, state.LIMIT, state.qbpp);
                var errval = codec.mapMErrvalToErrval(merrval);
                // T.87 A.5.2: the k = 0 error correction applies only when NEAR = 0.
                if (k == 0 and state.NEAR == 0) {
                    const b = state.contexts[0][ctx.q].B;
                    const n_i: i32 = @intCast(state.contexts[0][ctx.q].N);
                    if (2 * b + n_i - 1 < 0) errval = ~errval;
                }
                codec.updateState(&state, 0, ctx.q, errval);
                const signed_err = codec.applySign(errval, ctx.sign);
                const sample = codec.computeReconstructed(px, signed_err, state.MAXVAL, state.NEAR, state.RANGE);
                cur_line[x + 1] = sample;
                x += 1;
            }
        }
        // Drain cur_line → pixels (run mode wrote to cur_line; finalize).
        var xc: u32 = 0;
        while (xc < W) : (xc += 1) {
            const sample: i32 = cur_line[xc + 1];
            const out_idx: usize = (@as(usize, y) * @as(usize, W) + @as(usize, xc)) * bytes_per_sample;
            if (P <= 8) {
                pixels[out_idx] = @intCast(sample);
            } else {
                // Host-endian u16 — same convention as the lossless /
                // SOF2 12-bit cleanroom paths (`pixelsU16()` aliases).
                const v: u16 = @intCast(sample);
                std.mem.writeInt(u16, pixels[out_idx..][0..2], v, native_endian);
            }
        }
        @memcpy(prev_line, cur_line);
    }

    try report.checkEnd(&br, .scan_end);
    return types.Image{
        .pixels = pixels,
        .width = W,
        .height = H,
        .channels = 1,
        .bits_per_sample = P,
        .source_color_space = .grayscale,
        .layout = .grayscale,
    };
}

/// Run mode for a single component's pixel strip. T.87 §A.7; mirrors
/// charls' `decode_run_pixels` + `decode_run_interruption_pixel`.
///
/// `ci` selects the per-component **run_index** only. The regular-mode
/// and run-interruption *contexts* (`contexts_[]`,
/// `context_run_mode_[0..1]`) are SHARED across components in
/// line-interleaved mode (charls `scan.h::decode_lines`: only
/// `run_index` is loaded/saved per component; `contexts_` and
/// `context_run_mode_` are scan-wide). ILV=0 (planar) and ILV=2
/// (sample-interleaved) also pass `ci = 0` here.
///
/// Returns the number of pixels consumed (run length + 1 if a run-
/// interruption sample followed; or just run length at EOL).
pub fn decodeRun(
    state: *codec.ScanState,
    br: *bitstream.BitReader,
    ci: usize,
    ra: i32,
    cur_line: []i32,
    prev_line: []const i32,
    start_x: u32,
    W: u32,
) ScanError!u32 {
    const pixel_count: u32 = W - start_x;
    var index: u32 = 0;
    // Run-length: emit 1 << J[run_index] pixels per 1-bit, cap at
    // pixel_count; bump run_index up to 31 each time we emit a full
    // step. Stop on a 0 bit OR when we reach end-of-line.
    while (br.readBits(1) == 1) {
        const step: u32 = @as(u32, 1) << @intCast(codec.J_TABLE[state.run_index[ci]]);
        const count: u32 = @min(step, pixel_count - index);
        index += count;
        if (count == step and state.run_index[ci] < 31) state.run_index[ci] += 1;
        if (index == pixel_count) break;
    }
    if (index != pixel_count) {
        // Incomplete run — read residual bits.
        const j = codec.J_TABLE[state.run_index[ci]];
        if (j > 0) {
            const residual: u32 = br.readBits(@intCast(j));
            index += residual;
        }
    }
    if (index > pixel_count) return error.RunModeInvalid;

    // Fill run with Ra.
    var i: u32 = 0;
    while (i < index) : (i += 1) {
        cur_line[start_x + 1 + i] = ra;
    }

    if (start_x + index == W) return index; // EOL — no interruption

    // Run interruption sample at (start_x + index). T.87 §A.7.4 /
    // charls `decode_run_interruption_pixel`:
    //   - |Ra - Rb| <= NEAR → RItype 1 (flat region), predict from Ra.
    //   - otherwise         → RItype 0 (edge), predict from Rb with
    //                          sign(Rb - Ra) applied to the error.
    const rb_v: i32 = prev_line[start_x + index + 1];
    const ri_type: u8 = if (@abs(ra - rb_v) <= @as(i32, @intCast(state.NEAR))) 1 else 0;
    // Run-interruption context is shared across components (see fn doc).
    const rc = &state.run_contexts[0][ri_type];
    const k = codec.runModeGetK(rc, ri_type);
    const e_mapped = try codec.decodeGolombRice(
        br, k,
        @as(u8, @intCast(@as(i32, state.LIMIT) - codec.J_TABLE[state.run_index[ci]] - 1)),
        state.qbpp,
    );
    const errval = codec.runModeComputeError(rc, e_mapped, k, ri_type);
    codec.runModeUpdate(rc, errval, e_mapped, ri_type, state.RESET);

    const sample: i32 = if (ri_type == 0) blk: {
        // Edge case: predict from Rb, sign-flip error by sign(Rb - Ra).
        const s: i32 = if (rb_v > ra) 1 else if (rb_v < ra) -1 else 0;
        break :blk codec.computeReconstructed(rb_v, errval * s, state.MAXVAL, state.NEAR, state.RANGE);
    } else codec.computeReconstructed(ra, errval, state.MAXVAL, state.NEAR, state.RANGE);
    cur_line[start_x + index + 1] = sample;

    if (state.run_index[ci] > 0) state.run_index[ci] -= 1;
    return index + 1;
}

// ─────────────────────────────────────────────────────────────────
// Scan body — N-component line-interleaved (ILV=1), 8 or 16-bit.
// ─────────────────────────────────────────────────────────────────

/// Decode `W` pixels of one component's strip into `cur_line` (which
/// is `(W+2)`-wide, with index 0 reserved for the left sentinel and
/// indices 1..W holding the actual decoded samples). Uses the
/// per-component context state in `state.contexts[ci]` /
/// `state.run_index[ci]` / `state.run_contexts[ci]`.
///
/// This is the shared inner loop of `decodeScanMono` (ci = 0) and
/// `decodeScanLine` (ci = scan-component index, ILV=1). Algorithm
/// per T.87 §A.4–A.7; mirrors charls' `do_line<sample_type>`.
pub fn decodeLineForComponent(
    state: *codec.ScanState,
    br: *bitstream.BitReader,
    ci: usize,
    cur_line: []i32,
    prev_line: []const i32,
    W: u32,
) ScanError!void {
    // T.87 §A.1.2: at start of line, Ra ← Rb. Store at index 1 (index
    // 0 is the left-of-image sentinel, kept 0).
    cur_line[0] = prev_line[1];

    var x: u32 = 0;
    while (x < W) {
        const ra: i32 = cur_line[x];
        const rb: i32 = prev_line[x + 1];
        const rc: i32 = prev_line[x];
        const rd: i32 = if (x + 1 < W) prev_line[x + 2] else rb;

        const t1: i32 = @intCast(state.T1);
        const t2: i32 = @intCast(state.T2);
        const t3: i32 = @intCast(state.T3);
        const near_i: i32 = @intCast(state.NEAR);
        const q1 = codec.quantize(rd - rb, t1, t2, t3, near_i);
        const q2 = codec.quantize(rb - rc, t1, t2, t3, near_i);
        const q3 = codec.quantize(rc - ra, t1, t2, t3, near_i);
        const ctx = codec.computeContextIndex(q1, q2, q3);

        if (ctx.q == 0) {
            const consumed = try decodeRun(state, br, ci, ra, cur_line, prev_line, x, W);
            x += consumed;
        } else {
            // Regular-mode contexts are shared across components in
            // ILV=1 — only `run_index` is per-component (per charls
            // reference impl). Index `[0]` is the single canonical
            // table; `ci` is intentionally not used here.
            const c_correction: i32 = @as(i32, state.contexts[0][ctx.q].C);
            var px = codec.predictMed(ra, rb, rc);
            px += codec.applySign(c_correction, ctx.sign);
            if (px < 0) px = 0 else if (px > @as(i32, @intCast(state.MAXVAL))) px = @intCast(state.MAXVAL);

            const k = codec.computeK(
                state.contexts[0][ctx.q].N,
                state.contexts[0][ctx.q].A,
            );
            const merrval = try codec.decodeGolombRice(br, k, state.LIMIT, state.qbpp);
            var errval = codec.mapMErrvalToErrval(merrval);
            // T.87 A.5.2: the k = 0 error correction applies only when NEAR = 0.
            if (k == 0 and state.NEAR == 0) {
                const b = state.contexts[0][ctx.q].B;
                const n_i: i32 = @intCast(state.contexts[0][ctx.q].N);
                if (2 * b + n_i - 1 < 0) errval = ~errval;
            }
            codec.updateState(state, 0, ctx.q, errval);
            const signed_err = codec.applySign(errval, ctx.sign);
            const sample = codec.computeReconstructed(px, signed_err, state.MAXVAL, state.NEAR, state.RANGE);
            cur_line[x + 1] = sample;
            x += 1;
        }
    }
}

/// Decode a multi-component line-interleaved (ILV=1) JPEG-LS scan,
/// 8 or 16-bit precision. T.87 §A.2 line-interleaved decode: per scan
/// line, run a separate single-component pass for each component in
/// scan order, each using its own context state
/// (`state.contexts[c]`, `state.run_index[c]`, `state.run_contexts[c]`).
/// Output is pixel-interleaved in raster order to match the
/// `decodeScanRgb` (ILV=2) and library convention.
///
/// `scan.num_components` must be ≥ 2; ILV=1 with 1 component
/// degenerates to ILV=0 by the standard, and the dispatcher routes
/// that through `decodeScanMono`.
pub fn decodeScanLine(
    allocator: Allocator,
    data: []const u8,
    frame: *const FrameInfo,
    scan: *const ScanInfo,
    preset: *const PresetParams,
    report: *ScanReport,
) ScanError!types.Image {
    const P: u8 = frame.P;
    const nc: usize = scan.num_components;
    const bps: usize = if (P <= 8) 1 else 2;

    var state: codec.ScanState = undefined;
    initScanState(&state, P, scan.NEAR, preset.*, scan.derivation);

    var br = bitstream.BitReader.init(data);
    defer report.capture(&br);

    // T.87 B.2 and B.4: an MCU is V1 lines of the first scan component,
    // then V2 lines of the next, and so on, each component at its own plane
    // size (T.81 A.1.1). Lines past a plane's height only complete the last
    // MCU and are dropped.
    var dims: [4]PlaneDims = undefined;
    var vf: [4]u32 = undefined;
    for (0..nc) |c| {
        const fc = scan.comp_indices[c];
        dims[c] = planeDims(frame, fc);
        vf[c] = frame.components[fc].v_factor;
    }
    const mcu_rows: u32 = @intCast(std.math.divCeil(u64, frame.height, maxFactors(frame).v) catch unreachable);

    var planes: [4][]u8 = .{ &.{}, &.{}, &.{}, &.{} };
    var owned: usize = 0;
    defer for (planes[0..owned]) |plane| if (plane.len > 0) allocator.free(plane);
    var cur_lines: [4][]i32 = .{ &.{}, &.{}, &.{}, &.{} };
    var prev_lines: [4][]i32 = .{ &.{}, &.{}, &.{}, &.{} };
    defer {
        for (cur_lines) |buf| if (buf.len > 0) allocator.free(buf);
        for (prev_lines) |buf| if (buf.len > 0) allocator.free(buf);
    }
    for (0..nc) |c| {
        planes[c] = try allocator.alloc(u8, @as(usize, dims[c].w) * dims[c].h * bps);
        owned = c + 1;
        cur_lines[c] = try allocator.alloc(i32, @as(usize, dims[c].w) + 2);
        prev_lines[c] = try allocator.alloc(i32, @as(usize, dims[c].w) + 2);
        @memset(prev_lines[c], 0);
    }

    var rst_index: u3 = 0;
    var m: u32 = 0;
    while (m < mcu_rows) : (m += 1) {
        if (restartDue(scan, m)) {
            try report.checkEnd(&br, .interval);
            try restartAt(&state, &br, P, scan, preset.*, &rst_index);
            for (prev_lines[0..nc]) |line| @memset(line, 0);
        }
        for (0..nc) |c| {
            var v: u32 = 0;
            while (v < vf[c]) : (v += 1) {
                @memset(cur_lines[c], 0);
                try decodeLineForComponent(&state, &br, c, cur_lines[c], prev_lines[c], dims[c].w);
                const line = m * vf[c] + v;
                if (line < dims[c].h) {
                    const row = planes[c][@as(usize, line) * dims[c].w * bps ..][0 .. @as(usize, dims[c].w) * bps];
                    for (0..dims[c].w) |x| {
                        const sample = cur_lines[c][x + 1];
                        if (bps == 1) row[x] = @intCast(sample) else std.mem.writeInt(u16, row[2 * x ..][0..2], @intCast(sample), native_endian);
                    }
                }
                @memcpy(prev_lines[c], cur_lines[c]);
            }
        }
    }
    try report.checkEnd(&br, .scan_end);

    const equal = for (dims[0..nc]) |d| {
        if (d.w != frame.width or d.h != frame.height) break false;
    } else true;
    if (!equal) {
        // Unequal planes have no single raster; only `planes` callers get them.
        const out = scan.planes_out orelse return error.NotImplemented;
        for (0..nc) |c| {
            const fc = scan.comp_indices[c];
            out[fc] = .{
                .pixels = planes[c],
                .width = dims[c].w,
                .height = dims[c].h,
                .channels = 1,
                .bits_per_sample = P,
                .source_color_space = .grayscale,
                .layout = .grayscale,
            };
        }
        owned = 0;
        return emptyImage(allocator, P);
    }
    const samples: usize = @as(usize, frame.width) * frame.height;
    const pixels = try allocator.alloc(u8, samples * nc * bps);
    for (0..nc) |c| {
        for (0..samples) |i| @memcpy(pixels[(i * nc + c) * bps ..][0..bps], planes[c][i * bps ..][0..bps]);
    }
    return types.Image{
        .pixels = pixels,
        .width = frame.width,
        .height = frame.height,
        .channels = @intCast(nc),
        .bits_per_sample = P,
        .source_color_space = .rgb,
        .layout = .rgb,
    };
}

// ─────────────────────────────────────────────────────────────────
// Scan body — 3-component sample-interleaved, 8 or 16-bit precision.
// ─────────────────────────────────────────────────────────────────

test "decodeRun: a run residual past the end of the line is RunModeInvalid (finding 120)" {
    // RUNindex 12 gives J = 3: a 0 bit ends the run, then 3 residual bits.
    // Residual 7 on a 4-sample line overruns it. Bits: 0 111 0000.
    var state: codec.ScanState = undefined;
    initScanState(&state, 8, 0, .{}, .spec);
    state.run_index[0] = 12;
    try std.testing.expectEqual(@as(u8, 3), codec.J_TABLE[12]);
    var br = bitstream.BitReader.init(&.{ 0x70, 0x00, 0x00, 0x00 });
    var cur = [_]i32{0} ** 6;
    const prev = [_]i32{0} ** 6;
    try std.testing.expectError(error.RunModeInvalid, decodeRun(&state, &br, 0, 0, &cur, &prev, 0, 4));
}

test "every ScanFault is recognized and maps to its finding code" {
    const want = .{
        .{ error.GolombCodeInvalid, errors.FindingCode.jpegls_golomb_code_invalid },
        .{ error.RunModeInvalid, errors.FindingCode.jpegls_invalid_run_mode },
        .{ error.RestartMissing, errors.FindingCode.restart_marker_missing },
        .{ error.RestartUnexpected, errors.FindingCode.restart_marker_unexpected },
    };
    try std.testing.expectEqual(@typeInfo(ScanFault).error_set.?.len, want.len);
    inline for (want) |pair| {
        const fault: ScanFault = pair[0];
        try std.testing.expectEqual(@as(?ScanFault, fault), asFault(fault));
        try std.testing.expectEqual(pair[1], faultFinding(fault).code);
    }
    try std.testing.expectEqual(@as(?ScanFault, null), asFault(error.TruncatedStream));
}

test "resetMaxval follows T.87 A.2.1 for the MAXVAL in force" {
    var state: codec.ScanState = undefined;
    // MAXVAL 127: bpp 7, RANGE 128, qbpp 7, LIMIT 2*(7+8) = 30.
    state.resetMaxval(127, 0);
    try std.testing.expectEqual(@as(u8, 7), state.bpp);
    try std.testing.expectEqual(@as(u32, 128), state.RANGE);
    try std.testing.expectEqual(@as(u8, 7), state.qbpp);
    try std.testing.expectEqual(@as(u8, 30), state.LIMIT);
    // MAXVAL 128 needs 8 bits: bpp = ceil(log2(MAXVAL + 1)).
    state.resetMaxval(128, 0);
    try std.testing.expectEqual(@as(u8, 8), state.bpp);
    // MAXVAL 2, NEAR 1: RANGE = (2 + 2) / 3 + 1 = 2, so qbpp = 1 (no floor
    // of 2); bpp keeps its floor of 2.
    state.resetMaxval(2, 1);
    try std.testing.expectEqual(@as(u32, 2), state.RANGE);
    try std.testing.expectEqual(@as(u8, 1), state.qbpp);
    try std.testing.expectEqual(@as(u8, 2), state.bpp);
}

test "initScanState: the CharLS derivation codes from 2^P - 1, thresholds from the LSE MAXVAL" {
    var spec: codec.ScanState = undefined;
    var charls: codec.ScanState = undefined;
    const preset: PresetParams = .{ .MAXVAL = 100 };
    initScanState(&spec, 8, 0, preset, .spec);
    initScanState(&charls, 8, 0, preset, .charls);
    try std.testing.expectEqual(@as(u32, 100), spec.MAXVAL);
    try std.testing.expectEqual(@as(u32, 101), spec.RANGE);
    try std.testing.expectEqual(@as(u32, 255), charls.MAXVAL);
    try std.testing.expectEqual(@as(u32, 256), charls.RANGE);
    try std.testing.expectEqual(@as(u8, 8), charls.qbpp);
    // C.2.4.1.1.1 for MAXVAL 100 < 128: FACTOR 256 / 101 = 2, so T1 =
    // max(2, 3/2) = 2, T2 = max(3, 7/2) = 3, T3 = max(4, 21/2) = 10.
    for ([_]*const codec.ScanState{ &spec, &charls }) |s| {
        try std.testing.expectEqual(@as(u32, 2), s.T1);
        try std.testing.expectEqual(@as(u32, 3), s.T2);
        try std.testing.expectEqual(@as(u32, 10), s.T3);
    }
}
