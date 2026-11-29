//! JPEG-LS (T.87) sample-interleaved (ILV=2) scan decoding.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const codec = @import("jpegls_codec.zig");
const bitstream = @import("jpegls_bitstream");
const jls_markers = @import("jpegls_markers.zig");
const FrameInfo = jls_markers.FrameInfo;
const PresetParams = jls_markers.PresetParams;
const ScanInfo = jls_markers.ScanInfo;
const jls_scan = @import("jpegls_scan.zig");
const jls_report = @import("jpegls_report.zig");
const ScanError = jls_report.ScanError;
const ScanReport = jls_report.ScanReport;
const Tolerance = jls_report.Tolerance;
const initScanState = jls_scan.initScanState;
const native_endian = @import("builtin").cpu.arch.endian();
const restartAt = jls_scan.restartAt;
const restartDue = jls_scan.restartDue;
const restartBoundary = jls_scan.restartBoundary;

/// Decode a 3-component sample-interleaved (ILV=2) JPEG-LS scan,
/// 8 or 16-bit precision. Mirrors charls' `do_line<triplet<sample_type>>`.
/// Contexts are SHARED across components in sample-interleaved mode
/// (T.87 §A.3.5 + charls' single `contexts_[]` array per codec
/// instance); the run-interruption sample always uses
/// `context_run_mode_[0]` (edge) for all three components — the run
/// only initiates over identical triplets, so its termination implies
/// an edge.
pub fn decodeScanRgb(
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
    const pixels = try allocator.alloc(u8, @as(usize, W) * @as(usize, H) * 3 * bytes_per_sample);
    errdefer allocator.free(pixels);

    // (W+2) triplets per line × 3 components = (W+2)*3 i32 entries.
    //   indices 0..2    = left sentinel (col -1)
    //   indices 3..5    = pixel x=0
    //   ...
    //   indices 3*W..3*W+2 = pixel x=W-1
    //   indices 3*(W+1)..3*(W+1)+2 = right sentinel (unused; Rd replicates Rb at x=W-1)
    const line_len: usize = (@as(usize, W) + 2) * 3;
    const cur_line = try allocator.alloc(i32, line_len);
    defer allocator.free(cur_line);
    const prev_line = try allocator.alloc(i32, line_len);
    defer allocator.free(prev_line);
    @memset(prev_line, 0);

    var tol: Tolerance = .{ .lenient = report.lenient };
    var rst_index: u3 = 0;
    var y: u32 = 0;
    while (y < H) : (y += 1) {
        if (restartDue(scan, y)) {
            if (try restartBoundary(&tol, report, &state, &br, P, scan, preset.*, &rst_index)) @memset(prev_line, 0);
        }
        @memset(cur_line, 0);
        // T.87 §A.1.2: at start of line, Ra(comp) ← Rb(comp). The left
        // sentinel (col -1) of cur_line takes prev_line's col 0 values.
        cur_line[0] = prev_line[3];
        cur_line[1] = prev_line[4];
        cur_line[2] = prev_line[5];

        var x: u32 = 0;
        while (x < W) {
            // Gather per-component neighbors and quantized contexts.
            const t1_i: i32 = @intCast(state.T1);
            const t2_i: i32 = @intCast(state.T2);
            const t3_i: i32 = @intCast(state.T3);
            const near_i: i32 = @intCast(state.NEAR);

            var ra: [3]i32 = undefined;
            var rb: [3]i32 = undefined;
            var rc: [3]i32 = undefined;
            var rd: [3]i32 = undefined;
            var ctx: [3]codec.ContextLookup = undefined;
            var all_zero_q: bool = true;

            const cur_idx: usize = (@as(usize, x) + 1) * 3;
            const left_idx: usize = @as(usize, x) * 3;
            const right_idx: usize = (@as(usize, x) + 2) * 3;

            var ci: usize = 0;
            while (ci < 3) : (ci += 1) {
                ra[ci] = cur_line[left_idx + ci];
                rb[ci] = prev_line[cur_idx + ci];
                rc[ci] = prev_line[left_idx + ci];
                rd[ci] = if (x + 1 < W) prev_line[right_idx + ci] else rb[ci];
                const q1 = codec.quantize(rd[ci] - rb[ci], t1_i, t2_i, t3_i, near_i);
                const q2 = codec.quantize(rb[ci] - rc[ci], t1_i, t2_i, t3_i, near_i);
                const q3 = codec.quantize(rc[ci] - ra[ci], t1_i, t2_i, t3_i, near_i);
                ctx[ci] = codec.computeContextIndex(q1, q2, q3);
                if (ctx[ci].q != 0) all_zero_q = false;
            }

            if (tol.abandoned) {
                // An abandoned interval (Tolerance): MED prediction alone.
                for (0..3) |c| cur_line[cur_idx + c] = codec.predictMed(ra[c], rb[c], rc[c]);
                x += 1;
                continue;
            }
            x += decodeTripletAt(&state, &br, all_zero_q, ra, rb, rc, ctx, cur_line, prev_line, x, W) catch |err| {
                if (try tol.fault(report, &br, err)) continue;
                return err;
            };
        }
        // Drain decoded line → RGB-interleaved raster pixels.
        var xc: u32 = 0;
        while (xc < W) : (xc += 1) {
            const cidx: usize = (@as(usize, xc) + 1) * 3;
            const oidx: usize = (@as(usize, y) * @as(usize, W) + @as(usize, xc)) * 3 * bytes_per_sample;
            if (P <= 8) {
                pixels[oidx]     = @intCast(cur_line[cidx]);
                pixels[oidx + 1] = @intCast(cur_line[cidx + 1]);
                pixels[oidx + 2] = @intCast(cur_line[cidx + 2]);
            } else {
                const v0: u16 = @intCast(cur_line[cidx]);
                const v1: u16 = @intCast(cur_line[cidx + 1]);
                const v2: u16 = @intCast(cur_line[cidx + 2]);
                std.mem.writeInt(u16, pixels[oidx..][0..2], v0, native_endian);
                std.mem.writeInt(u16, pixels[oidx + 2 ..][0..2], v1, native_endian);
                std.mem.writeInt(u16, pixels[oidx + 4 ..][0..2], v2, native_endian);
            }
        }
        @memcpy(prev_line, cur_line);
    }

    if (!tol.abandoned) try report.checkEnd(&br, .scan_end);
    return types.Image{
        .pixels = pixels,
        .width = W,
        .height = H,
        .channels = 3,
        .bits_per_sample = P,
        .source_color_space = .rgb,
        .layout = .rgb,
    };
}

/// Decode the triplet at `x` in regular mode, or the run that starts there
/// (`all_zero_q`); returns how many triplets it set.
inline fn decodeTripletAt(
    state: *codec.ScanState,
    br: *bitstream.BitReader,
    all_zero_q: bool,
    ra: [3]i32,
    rb: [3]i32,
    rc: [3]i32,
    ctx: [3]codec.ContextLookup,
    cur_line: []i32,
    prev_line: []const i32,
    x: u32,
    W: u32,
) ScanError!u32 {
    if (all_zero_q) return decodeRunRgb(state, br, ra, cur_line, prev_line, x, W);
    const cur_idx: usize = (@as(usize, x) + 1) * 3;
    var ci: usize = 0;
    while (ci < 3) : (ci += 1) {
        const cstate = &state.contexts[0][ctx[ci].q];
        var px = codec.predictMed(ra[ci], rb[ci], rc[ci]);
        px += codec.applySign(@as(i32, cstate.C), ctx[ci].sign);
        if (px < 0) px = 0 else if (px > @as(i32, @intCast(state.MAXVAL))) px = @intCast(state.MAXVAL);

        const k = codec.computeK(cstate.N, cstate.A);
        const merrval = try codec.decodeGolombRice(br, k, state.LIMIT, state.qbpp);
        var errval = codec.mapMErrvalToErrval(merrval);
        // T.87 A.5.2: the k = 0 error correction applies only when NEAR = 0.
        if (k == 0 and state.NEAR == 0) {
            const b = cstate.B;
            const n_i: i32 = @intCast(cstate.N);
            if (2 * b + n_i - 1 < 0) errval = ~errval;
        }
        codec.updateState(state, 0, ctx[ci].q, errval);
        const signed_err = codec.applySign(errval, ctx[ci].sign);
        const sample = codec.computeReconstructed(px, signed_err, state.MAXVAL, state.NEAR, state.RANGE);
        cur_line[cur_idx + ci] = sample;
    }
    return 1;
}

/// Triplet run mode. The run-length code itself is byte-identical to
/// the mono path (one J-table-indexed state); the interruption sample
/// decodes three errors via `context_run_mode_[0]` and reconstructs
/// each component via `Rb + Errval * sign(Rb - Ra)` per charls'
/// `decode_run_interruption_pixel(triplet)`.
pub fn decodeRunRgb(
    state: *codec.ScanState,
    br: *bitstream.BitReader,
    ra: [3]i32,
    cur_line: []i32,
    prev_line: []const i32,
    start_x: u32,
    W: u32,
) ScanError!u32 {
    const pixel_count: u32 = W - start_x;
    var index: u32 = 0;
    while (br.readBits(1) == 1) {
        const step: u32 = @as(u32, 1) << @intCast(codec.J_TABLE[state.run_index[0]]);
        const count: u32 = @min(step, pixel_count - index);
        index += count;
        if (count == step and state.run_index[0] < 31) state.run_index[0] += 1;
        if (index == pixel_count) break;
    }
    if (index != pixel_count) {
        const j = codec.J_TABLE[state.run_index[0]];
        if (j > 0) {
            const residual: u32 = br.readBits(@intCast(j));
            index += residual;
        }
    }
    if (index > pixel_count) return error.RunModeInvalid;

    // Fill run with Ra triplet.
    var i: u32 = 0;
    while (i < index) : (i += 1) {
        const cidx: usize = (@as(usize, start_x) + 1 + @as(usize, i)) * 3;
        cur_line[cidx]     = ra[0];
        cur_line[cidx + 1] = ra[1];
        cur_line[cidx + 2] = ra[2];
    }

    if (start_x + index == W) return index;

    // Run interruption sample. Per charls' triplet path, all three
    // components use context_run_mode_[0] (RItype = 0, edge case)
    // since the run was over identical triplets.
    const cur_idx: usize = (@as(usize, start_x) + @as(usize, index) + 1) * 3;
    const rb: [3]i32 = .{
        prev_line[cur_idx],
        prev_line[cur_idx + 1],
        prev_line[cur_idx + 2],
    };
    const rc = &state.run_contexts[0][0];
    var ci: usize = 0;
    while (ci < 3) : (ci += 1) {
        const k = codec.runModeGetK(rc, 0);
        const e_mapped = try codec.decodeGolombRice(
            br, k,
            @as(u8, @intCast(@as(i32, state.LIMIT) - codec.J_TABLE[state.run_index[0]] - 1)),
            state.qbpp,
        );
        const errval = codec.runModeComputeError(rc, e_mapped, k, 0);
        codec.runModeUpdate(rc, errval, e_mapped, 0, state.RESET);
        // charls' `sign(n) = (n >> 31) | 1` collapses to +1 / -1 (never 0)
        // unlike a standard signum. When `rb == ra` the encoder used +1
        // here, so the round-trip relies on the same convention.
        const sgn: i32 = if (rb[ci] - ra[ci] < 0) -1 else 1;
        const sample = codec.computeReconstructed(rb[ci], errval * sgn, state.MAXVAL, state.NEAR, state.RANGE);
        cur_line[cur_idx + ci] = sample;
    }

    if (state.run_index[0] > 0) state.run_index[0] -= 1;
    return index + 1;
}

