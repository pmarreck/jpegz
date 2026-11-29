//! Cleanroom lossless JPEG decoder (T.81 SOF3).
//!
//! T.81 §H — predictive lossless coding. No DCT, no quantization, no
//! IDCT rounding: each sample is reconstructed exactly as
//! `(predictor + diff) mod 2^precision`, where `diff` is the
//! Huffman-coded difference between the actual sample and the
//! predictor. The decoder uses one of seven predictor formulas
//! (selected via Ss in the SOS) computed from neighbors a (left),
//! b (above), and c (above-left).
//!
//! Coverage (2026-05-16 audit — 13 fixtures byte-perfect vs
//! libjpeg-turbo wrapper):
//!   - Precision 2..16 (gray8 / 12 / 14 / 16 fixtures all byte-exact).
//!   - 1- and 3-component (RGB lossless byte-exact), and 2- and 4-component
//!     frames (DNG CFA tiles) as raw component samples, exact against
//!     libjpeg-turbo-encoded formula samples.
//!   - All 7 predictors (Ss = 1..7) — each tested independently.
//!   - DRI / restart markers (lossless_16x16_gray_dri.jpg byte-exact).
//!
//! Output byte ordering: P ≤ 8 → `[]u8`; P > 8 → `[]u8` aliasing host-
//! endian `[]u16` (consumers reinterpret via `image.pixelsU16()`).
//!
//! Out of scope (falls back to libjpeg_wrapper via NotImplemented):
//!   - Non-1×1 component sampling factors (rare; tiff-with-jpeg-
//!     compression occasionally uses subsampled lossless).
//!
//! Reference: ITU-T T.81 §H.1 (Lossless mode, Annex H).

const std = @import("std");
const segment_mod = @import("segment.zig");
const Allocator = std.mem.Allocator;
const errors = @import("../core/errors.zig");
const types = @import("../core/types.zig");
const bitstream = @import("bitstream.zig");
const huffman = @import("huffman.zig");
const findings_mod = @import("findings.zig");

pub const Error = errors.DecodeError;
const lframe = @import("lossless_frame.zig");
const RestartCtx = lframe.RestartCtx;
const ComponentInfo = lframe.ComponentInfo;
const FrameInfo = lframe.FrameInfo;
const ScanInfo = lframe.ScanInfo;
const parseSof = lframe.parseSof;
const parseDht = lframe.parseDht;
const parseSos = lframe.parseSos;
const sampleAt = lframe.sampleAt;
const writeSample = lframe.writeSample;
const computePredictorAt = lframe.computePredictorAt;
/// SOF3 syntax validation (see lossless_validate.zig).
pub const validate = @import("lossless_validate.zig").validate;
const OutOfRange = @import("lossless_recon.zig").OutOfRange;
const SectionWatch = @import("section_watch.zig").SectionWatch;
const table_repair = @import("table_repair.zig");
const restart_resync = @import("restart_resync.zig");

/// Optional findings sink + future knobs. Mirrors the pattern in
/// `baseline.zig`. Emit sites in lossless are the pre-SOS marker
/// walker (`extraneous_bytes_before_marker`, `entropy_fill_bytes`)
/// and the in-scan RST handler when `lenient = true` is set
/// (`restart_marker_missing` / `restart_marker_unexpected`).
/// Sample-stream tolerance is intentionally NOT added — a single
/// missing sample would cascade through the predictor chain.
pub const DecodeOptions = struct {
    findings_sink: ?*findings_mod.FindingsSink = null,
    /// When true + `findings_sink` attached, the decoder recovers
    /// from RST cycle mismatches and missing RST markers. Strict
    /// mode (default) returns `error.InvalidMarker`.
    lenient: bool = false,
};

/// Decode a lossless JPEG (T.81 SOF3).
///
/// FindingsSink: the pre-SOS marker walker tolerates "extraneous bytes
/// before marker" (T.81 §B.1.1.2 marker self-synchronization, mirroring
/// baseline). The walker scans forward past garbage to the next 0xFF
/// and emits `Finding(.warn, .extraneous_bytes_before_marker)` if a
/// sink is attached. Sample-stream tolerance is NOT added — a missing
/// sample would cascade through the predictor chain making recovery
/// meaningless.
///
/// Out-of-scope variants return `error.NotImplemented` (non-1×1
/// sampling factors, point transform Al > 0). The 13-fixture byte-
/// perfect coverage vs libjpeg-turbo wrapper (2026-05-16 audit) is
/// preserved: precision 2..16, 1- and 3-component, DRI > 0, all 7
/// predictors.
pub fn decode(allocator: Allocator, data: []const u8) Error!types.Image {
    return decodeWithOptions(allocator, data, .{});
}

pub fn decodeWithOptions(allocator: Allocator, data: []const u8, options: DecodeOptions) Error!types.Image {
    if (data.len < 4) return error.TruncatedStream;
    if (data[0] != 0xFF or data[1] != 0xD8) return error.InvalidMarker;

    var pos: usize = 2;
    var frame: ?FrameInfo = null;
    var dc_tables: [4]?huffman.HuffmanTable = .{ null, null, null, null };
    var saw_eoi = false;
    var seen_sof = false;
    var pixels: ?[]u8 = null;
    var restart_interval: u16 = 0;
    errdefer if (pixels) |p| allocator.free(p);

    while (pos + 1 < data.len and !saw_eoi) {
        // Tolerate "extraneous bytes before marker" per T.81 §B.1.1.2 —
        // markers are self-synchronizing. Scan forward to the next
        // 0xFF; emit a warn finding (libjpeg JWRN_EXTRANEOUS_DATA
        // parity) when a sink is attached.
        const skip_start = pos;
        pos = segment_mod.skipExtraneous(data, pos);
        if (pos > skip_start) {
            if (options.findings_sink) |sink| {
                var buf: [96]u8 = undefined;
                const next_marker: u8 = if (pos + 1 < data.len) data[pos + 1] else 0;
                const detail = std.fmt.bufPrint(&buf, "Corrupt JPEG data: {d} extraneous bytes before marker 0x{x:0>2}", .{ pos - skip_start, next_marker }) catch buf[0..0];
                sink.emit(.warn, .extraneous_bytes_before_marker, @intCast(skip_start), detail) catch return error.OutOfMemory;
            }
        }
        if (pos + 1 >= data.len) return error.TruncatedStream;
        // Skip 0xFF padding bytes (T.81 §B.1.1.2 fill); emit warn so
        // strict validators see deviations from canonical encoding.
        const fill_start = pos;
        while (pos + 1 < data.len and data[pos + 1] == 0xFF) pos += 1;
        if (pos > fill_start) {
            if (options.findings_sink) |sink| {
                var buf: [80]u8 = undefined;
                const next_marker: u8 = if (pos + 1 < data.len) data[pos + 1] else 0;
                const detail = std.fmt.bufPrint(&buf, "{d} extra 0xFF fill byte(s) before marker 0x{x:0>2}", .{ pos - fill_start, next_marker }) catch buf[0..0];
                sink.emit(.warn, .entropy_fill_bytes, @intCast(fill_start), detail) catch return error.OutOfMemory;
            }
        }
        if (pos + 1 >= data.len) return error.TruncatedStream;
        const marker = data[pos + 1];
        pos += 2;
        switch (marker) {
            0xD9 => {
                saw_eoi = true;
                break;
            },
            0xC3 => { // SOF3 — lossless predictive
                frame = try parseSof(data, pos);
                // v1 supports 8/12/14/16-bit precision (any P in 2..16
                // per T.81 §H.1, but cjpeg only emits 8/12/16; 14 lands
                // via DNG raw). Output is u8-packed for P≤8 and
                // u16 host-endian for P>8.
                if (frame.?.precision < 2 or frame.?.precision > 16)
                    return error.NotImplemented;
                seen_sof = true;
                var i: usize = 0;
                while (i < frame.?.num_components) : (i += 1) {
                    const c = &frame.?.components[i];
                    if (c.h_factor != 1 or c.v_factor != 1) return error.NotImplemented;
                }
                pos += parseSegmentLength(data, pos);
            },
            0xC0, 0xC1, 0xC2 => return error.NotImplemented, // not lossless
            0xC9, 0xCA, 0xCB => return error.NotImplemented, // arithmetic
            0xC4 => { // DHT — only DC tables matter for lossless
                try parseDht(data, pos, &dc_tables);
                pos += parseSegmentLength(data, pos);
            },
            0xDB => { // DQT — irrelevant for lossless; skip body
                pos += parseSegmentLength(data, pos);
            },
            0xDD => { // DRI — restart interval (T.81 §F.2.1.3)
                const seg_len = parseSegmentLength(data, pos);
                if (seg_len != 4 or pos + seg_len > data.len) return error.TruncatedStream;
                restart_interval = (@as(u16, data[pos + 2]) << 8) | data[pos + 3];
                pos += seg_len;
            },
            0xDA => { // SOS
                if (!seen_sof) return error.InvalidMarker;
                const scan = try parseSos(data, pos, &frame.?, options.lenient);
                // Scan must cover all frame components in a single pass
                // (no progressive concept of "scan refines a subset"
                // exists in lossless; T.81 §H.1.2.1).
                if (scan.num_components != frame.?.num_components) return error.NotImplemented;
                if (scan.predictor < 1 or scan.predictor > 7) return error.NotImplemented;
                pos += parseSegmentLength(data, pos);
                pixels = try decodeScan(allocator, data, pos, &frame.?, &dc_tables, &scan, restart_interval, options);
                // Lossless decode is single-pass; assume EOI follows.
                break;
            },
            0x01, 0xD0...0xD7 => continue, // standalone markers
            else => pos += parseSegmentLength(data, pos), // skip APPn/COM/etc.
        }
    }

    if (!seen_sof) return error.InvalidMarker;
    if (pixels == null) return error.TruncatedStream;

    const nc = frame.?.num_components;
    return types.Image{
        .pixels = pixels.?,
        .width = frame.?.width,
        .height = frame.?.height,
        .channels = nc,
        .bits_per_sample = frame.?.precision,
        // For lossless, libjpeg-turbo does NO YCbCr→RGB conversion: the
        // raw component samples ARE the output. cjpeg with PPM input
        // writes R, G, B as-is. Mark as RGB for 3 components, grayscale
        // for 1. Two or four components (a DNG CFA tile pairs one
        // component per CFA color) carry no color model in SOF3, so they
        // are raw `components`, never guessed as CMYK.
        .source_color_space = switch (nc) {
            1 => .grayscale,
            3 => .rgb,
            else => .unknown,
        },
        .layout = switch (nc) {
            1 => .grayscale,
            3 => .rgb,
            else => .components,
        },
    };
}

const parseSegmentLength = @import("segment.zig").parseSegmentLength;

/// At a restart boundary of a tolerant decode: evidence of a damaged
/// Huffman table stops the scan (owner, 2026-11-28; section_watch.zig), and
/// the rest of its samples reconstruct with zero differences.
fn watchBoundary(data: []const u8, br: *bitstream.BitReader, entropy_start: usize, watch: *SectionWatch, abandoned: *bool, interval_start: u64, layout: *const table_repair.Layout, sink: ?*findings_mod.FindingsSink) Error!void {
    if (watch.stopped) return;
    const failed = abandoned.* or !table_repair.boundaryClean(br);
    if (!try watch.atBoundary(data, entropy_start, layout, failed, interval_start, entropy_start + br.byte_pos, sink)) return;
    br.skipToScanEnd();
    abandoned.* = true;
}

/// One difference (T.81 H.1.2.2): a Huffman-coded category, then that many
/// amplitude bits. SSSS=16 is the difference 32768, with no extra bits.
/// Differences are taken modulo 2^16 at every precision, and predictors 4
/// to 7 can leave the P-bit range, so a valid file below 16 bits can need it
/// (libjpeg-turbo writes them at 15 bits with predictor 4). A fault records
/// the finding the SOF3 validator gives it: data running into a marker is
/// a premature end, a code matching no table entry 74 and a category past
/// 16 is 58, both exact at the code.
fn decodeDifference(br: *bitstream.BitReader, table: *const huffman.HuffmanTable, entropy_start: usize, options: DecodeOptions) Error!i32 {
    const mark = br.mark();
    const ssss: u8 = table.decode(br) catch {
        if (options.findings_sink) |sink| if (br.marker_seen) {
            try sink.emit(.warn, .insufficient_data, @intCast(entropy_start + br.byte_pos), "Corrupt JPEG data: premature end of data segment");
        } else {
            try sink.emitExact(.fail, .entropy_decode_invalid, entropy_start + br.markOffset(mark), "difference Huffman code matches no table entry");
        };
        return error.BackendError;
    };
    if (ssss > 16) {
        if (options.findings_sink) |sink| {
            var buf: [80]u8 = undefined;
            try sink.emitExact(.fail, .dct_coefficient_overflow, entropy_start + br.markOffset(mark), std.fmt.bufPrint(&buf, "difference category {d} exceeds 16 (T.81 H.1.2.2)", .{ssss}) catch buf[0..0]);
        }
        return error.BackendError;
    }
    if (ssss == 16) return 32768;
    if (ssss == 0) return 0;
    const bits = br.readBits(@intCast(ssss)) catch {
        if (options.findings_sink) |sink| try sink.emit(.warn, .insufficient_data, @intCast(entropy_start + br.byte_pos), "Corrupt JPEG data: premature end of data segment");
        return error.TruncatedStream;
    };
    return huffman.extendSign(bits, @intCast(ssss));
}

/// Tolerant decoding at a scan end the boundary check rejected: record what
/// the reader found (mixed pad bits are already reported), then move to the
/// next marker. Whole bytes after the padding are FAIL 8 at the first.
fn reportScanEnd(br: *bitstream.BitReader, err: anyerror, entropy_start: usize, options: DecodeOptions) Error!void {
    const trailing = if (err == error.InvalidEntropyBoundary) br.trailingBytesAfterPadding() else null;
    const from = br.byte_pos;
    br.abandonToMarker();
    const sink = options.findings_sink orelse return;
    var buf: [96]u8 = undefined;
    if (trailing) |t| {
        try sink.emitExact(.fail, .extraneous_bytes_before_marker, entropy_start + t.first, std.fmt.bufPrint(&buf, "{d} whole {s} after valid padding before marker 0x{X:0>2}", .{ t.count, if (t.count == 1) "byte" else "bytes", t.marker }) catch buf[0..0]);
    } else if (err == error.PaddingZeroBits) {
        if (br.marker_seen and br.byte_pos > from) {
            const n = br.byte_pos - from;
            try sink.emit(.fail, .extraneous_bytes_before_marker, @intCast(entropy_start + from), std.fmt.bufPrint(&buf, "{d} whole {s} after zero padding before marker 0x{X:0>2}", .{ n, if (n == 1) "byte" else "bytes", br.marker_byte }) catch buf[0..0]);
        }
    } else if (err == error.InvalidEntropyBoundary) {
        try sink.emit(.fail, .huffman_table_corrupt, @intCast(entropy_start + from), "invalid lossless Huffman entropy at scan end");
    }
}

/// Decode the entropy-coded scan into a `width*height`-byte pixel
/// buffer. Sample reconstruction per T.81 §H.1.2:
///   sample[x,y] = (predictor(x,y) + diff[x,y]) mod 2^16
/// at every precision, with predictor selected by Ss (1..7) and special
/// handling for the first sample of the image and the first sample of
/// each row. Damaged data can leave a sample above 2^P - 1; later
/// predictions use that 16-bit value, as libjpeg-turbo's UNDIFFERENCE does
/// (`& 0xFFFF`), and the output is (sample << Pt) truncated to the
/// sample container, as its scaler casts it.
fn decodeScan(
    allocator: Allocator,
    data: []const u8,
    entropy_start: usize,
    frame: *const FrameInfo,
    dc_tables: *const [4]?huffman.HuffmanTable,
    scan: *const ScanInfo,
    restart_interval: u16,
    options: DecodeOptions,
) Error![]u8 {
    const width: usize = frame.width;
    const height: usize = frame.height;
    if (width == 0) return error.InvalidMarker;
    // T.81 H.1.1: lossless restarts span whole MCU rows. All supported
    // components use 1x1 sampling, so an MCU row contains width MCUs.
    if (restart_interval % width != 0) return error.InvalidMarker;
    const nc: usize = scan.num_components;
    const sample_bytes: usize = if (frame.precision <= 8) 1 else 2;
    // Output is interleaved per-pixel: pixel(x,y) starts at
    // out[(y*width + x)*nc*sample_bytes]. For P>8 each sample is
    // u16 host-endian — same shape libjpeg-turbo's jpeg16_ path emits.
    // Reconstruction works in 16-bit samples (see above); at P <= 8 the
    // result is narrowed into a separate one-byte-per-sample buffer.
    const work = try allocator.alloc(u8, width * height * nc * 2);
    errdefer allocator.free(work);
    @memset(work, 0);

    // Per-component Huffman table pointers (indexed by scan-component
    // position 0..nc-1, NOT by frame component index). Predictor state
    // is per-component too.
    var dc_tables_per_comp: [4]*const huffman.HuffmanTable = undefined;
    {
        var i: usize = 0;
        while (i < nc) : (i += 1) {
            const ci = scan.comp_indices[i];
            const comp = &frame.components[ci];
            // Take a pointer to the optional's payload after verifying
            // it's set. Lifetime is the parent decode function's locals.
            if (dc_tables[comp.dc_table] == null) return error.InvalidMarker;
            dc_tables_per_comp[i] = &dc_tables[comp.dc_table].?;
        }
    }
    // The tables a damaged-table hypothesis can name, and what one restart
    // interval codes, for the repair search (section_watch.zig).
    var watch: SectionWatch = .{};
    var layout: table_repair.Layout = .{ .kind = .lossless, .n_blocks = nc, .mcus = restart_interval, .precision = frame.precision };
    for (scan.comp_indices[0..nc], 0..) |ci, i| {
        const t: u2 = @truncate(frame.components[ci].dc_table);
        watch.use(.{ .class = .dc, .id = t });
        layout.blocks[i] = .{ .dc = t };
    }
    var interval_start: u64 = entropy_start;

    // Initial predictor for the very first sample: 2^(P - Pt - 1).
    // For 8-bit Pt=0: initial = 128.
    const precision: u8 = frame.precision;
    const pt: u4 = scan.point_transform;
    const initial_pred: i32 = @as(i32, 1) << @intCast(@as(u8, precision) - @as(u8, pt) - 1);

    var br = bitstream.BitReader.init(data[entropy_start..]);
    var rst: RestartCtx = .{ .interval = restart_interval };
    // Finding 78: samples above 2^(P - Pt) - 1 before the point transform.
    const max_reduced: i32 = (@as(i32, 1) << @intCast(precision - pt)) - 1;
    var out_of_range: OutOfRange = .{};
    // A fault abandoned the rest of the restart interval (owner, 2026-11-28):
    // its samples reconstruct with zero differences until the next restart.
    var abandoned = false;

    // For multi-component scans, per T.81 §A.2.4 / §H.1.2.1, samples are
    // interleaved per-MCU. With 1×1 sampling everywhere (our v1 limit),
    // each MCU = 1 sample per component, in scan-component order. So the
    // outer iteration is the same as single-component (per-pixel walk),
    // with an inner loop over components.
    var y: usize = 0;
    while (y < height) : (y += 1) {
        var x: usize = 0;
        while (x < width) : (x += 1) {
            // Per T.81 §F.2.1.3: every `restart_interval` MCUs the
            // entropy stream realigns. For lossless 1×1, each MCU = 1
            // sample per component. After RST, the next MCU's first
            // sample uses the initial predictor (per §H.1.2.2).
            if (rst.interval > 0 and rst.samples_since == rst.interval) restart: {
                if (options.lenient) try watchBoundary(data, &br, entropy_start, &watch, &abandoned, interval_start, &layout, options.findings_sink);
                // After an abandoned interval the reader is at the next
                // marker. Any marker but an RST ends the scan, so its
                // remaining intervals stay abandoned.
                if (abandoned and !(br.marker_seen and br.marker_byte >= 0xD0 and br.marker_byte <= 0xD7)) {
                    // Its later intervals are not data, so they are not
                    // judged either.
                    watch.stopped = true;
                    rst.expected_rst = 0xD0 + ((rst.expected_rst - 0xD0 + 1) & 0x07);
                    rst.samples_since = 0;
                    rst.force_initial = true;
                    break :restart;
                }
                abandoned = false;
                // Validate before discarding padding. A copy preserves the
                // existing cursor when opt-in recovery needs to resynchronize.
                var boundary = br;
                var zero_padding = false;
                if (boundary.finishHuffmanSegment()) |_| {} else |err| if (err == error.PaddingZeroBits) {
                    // A known encoder defect (finding 63): WARN and continue.
                    zero_padding = true;
                    if (options.findings_sink) |sink| try sink.emitZeroPadding(entropy_start + boundary.padByteOffset(), boundary.padBitCount());
                } else {
                    if (err == error.PaddingNotOnes) {
                        if (options.findings_sink) |sink| try sink.emitExact(.fail, .entropy_padding_not_ones, entropy_start + boundary.padByteOffset(), "mixed Huffman pad bits before restart marker (T.81 F.1.2.3)");
                    }
                    if (!options.lenient) return error.BackendError;
                    // Whole bytes after valid padding: extraneous when the
                    // expected RST follows them (FAIL 8, skipped as libjpeg
                    // does); otherwise that RST is missing and they are the
                    // next interval (56).
                    const trailing = if (err == error.InvalidEntropyBoundary) br.trailingBytesAfterPadding() else null;
                    if (trailing) |t| {
                        if (try restart_resync.trailingBytes(&br, entropy_start, rst.expected_rst, t, options.findings_sink)) {
                            rst.expected_rst = 0xD0 + ((rst.expected_rst - 0xD0 + 1) & 0x07);
                            rst.samples_since = 0;
                            rst.force_initial = true;
                            break :restart;
                        }
                    } else if (err != error.PaddingNotOnes) if (options.findings_sink) |sink| {
                        try sink.emit(.fail, .huffman_table_corrupt, @intCast(entropy_start + br.byte_pos), "invalid Huffman entropy or padding at restart boundary");
                    };
                }
                // Data left before the expected RST belongs to this interval,
                // even after pad bits the check accepted (restart_resync.zig).
                if (options.lenient) try restart_resync.toExpectedRst(&br, entropy_start, rst.expected_rst, zero_padding, options.findings_sink);
                br.seekToMarker();
                if (!br.marker_seen) {
                    if (options.lenient) {
                        if (options.findings_sink) |sink| {
                            sink.emit(.warn, .restart_marker_missing, @intCast(entropy_start + br.byte_pos), "expected RSTm marker not found at restart-interval boundary; continuing with reset predictors") catch return error.OutOfMemory;
                        }
                        rst.expected_rst = 0xD0 + ((rst.expected_rst - 0xD0 + 1) & 0x07);
                        rst.samples_since = 0;
                        rst.force_initial = true;
                    } else {
                        return error.InvalidMarker;
                    }
                } else if (br.marker_byte != rst.expected_rst) {
                    const got_rst = br.marker_byte >= 0xD0 and br.marker_byte <= 0xD7;
                    if (options.lenient and got_rst) {
                        if (options.findings_sink) |sink| {
                            var buf: [96]u8 = undefined;
                            const detail = std.fmt.bufPrint(&buf, "expected RST{d} (0x{x:0>2}) but got RST{d} (0x{x:0>2})", .{ rst.expected_rst - 0xD0, rst.expected_rst, br.marker_byte - 0xD0, br.marker_byte }) catch buf[0..0];
                            // Exact: the reader is at the marker.
                            sink.emitExact(.warn, .restart_marker_unexpected, entropy_start + br.byte_pos, detail) catch return error.OutOfMemory;
                        }
                        // libjpeg's resync (restart_resync.zig): stale markers
                        // are skipped, a marker one or two ahead is left for
                        // the next boundary (this interval is missing, so its
                        // samples reconstruct with zero differences), and the
                        // count stays the decoder's own.
                        var action = restart_resync.decide(&br, rst.expected_rst);
                        while (action == .behind) {
                            br.skipPastMarker();
                            br.abandonToMarker();
                            action = if (br.marker_seen and br.marker_byte >= 0xD0 and br.marker_byte <= 0xD7) restart_resync.decide(&br, rst.expected_rst) else .ahead;
                        }
                        if (action == .take) br.skipPastMarker() else abandoned = true;
                        rst.expected_rst = 0xD0 + ((rst.expected_rst - 0xD0 + 1) & 0x07);
                        rst.samples_since = 0;
                        rst.force_initial = true;
                    } else if (options.lenient and br.marker_byte != 0xDC) {
                        // Another marker where an RST belongs ends the scan's
                        // data (56, as in the SOF3 walk): its later intervals are
                        // abandoned and the picture is kept.
                        if (options.findings_sink) |sink| {
                            var buf: [64]u8 = undefined;
                            if (br.marker_byte == 0xD9) {
                                try sink.emitExact(.fail, .truncated_stream, entropy_start + br.byte_pos, "EOI where a restart marker and further restart intervals belong");
                            } else try sink.emitExact(.fail, .restart_marker_missing, entropy_start + br.byte_pos, std.fmt.bufPrint(&buf, "marker 0x{x:0>2} where RST{d} belongs", .{ br.marker_byte, rst.expected_rst - 0xD0 }) catch buf[0..0]);
                        }
                        abandoned = true;
                        watch.stopped = true;
                        rst.expected_rst = 0xD0 + ((rst.expected_rst - 0xD0 + 1) & 0x07);
                        rst.samples_since = 0;
                        rst.force_initial = true;
                    } else {
                        return error.InvalidMarker;
                    }
                } else {
                    rst.expected_rst = 0xD0 + ((rst.expected_rst - 0xD0 + 1) & 0x07);
                    br.skipPastMarker();
                    rst.samples_since = 0;
                    rst.force_initial = true;
                }
            }
            if (rst.samples_since == 0) interval_start = entropy_start + br.byte_pos;
            const mcu_mark = br.mark();
            var ci_scan: usize = 0;
            while (ci_scan < nc) : (ci_scan += 1) {
                const pred: i32 = if ((x == 0 and y == 0) or rst.force_initial)
                    initial_pred
                else if (rst.samples_since < width)
                    sampleAt(work, 2, y, x - 1, width, nc, ci_scan)
                else if (x == 0)
                    sampleAt(work, 2, y - 1, x, width, nc, ci_scan)
                else
                    computePredictorAt(scan.predictor, work, 2, x, y, width, nc, ci_scan);

                // An abandoned interval reconstructs with zero differences.
                const diff: i32 = if (abandoned) 0 else decodeDifference(&br, dc_tables_per_comp[ci_scan], entropy_start, options) catch |err| skip: {
                    if (!options.lenient) return err;
                    watch.reading = .{ .class = .dc, .id = layout.blocks[ci_scan].dc };
                    watch.fault();
                    abandoned = true;
                    br.abandonToMarker();
                    break :skip 0;
                };
                const sample: i32 = (pred + diff) & 0xFFFF;
                writeSample(work, 2, y, x, width, nc, ci_scan, @intCast(sample));
                if (sample > max_reduced)
                    out_of_range.note(frame.components[scan.comp_indices[ci_scan]].id, @intCast(sample), entropy_start + br.markOffset(mcu_mark));
            }
            // After the MCU's components are all decoded, clear the
            // initial-predictor flag and bump the per-RST counter.
            rst.force_initial = false;
            rst.samples_since += 1;
        }
    }

    // An abandoned interval already left the reader at the marker, if any.
    const marker: ?u8 = if (abandoned) (if (br.marker_seen) br.marker_byte else null) else br.finishHuffmanSegment() catch |err| zero: {
        if (err == error.PaddingNotOnes) {
            if (options.findings_sink) |sink| try sink.emitExact(.fail, .entropy_padding_not_ones, entropy_start + br.padByteOffset(), "mixed Huffman pad bits before scan marker (T.81 F.1.2.3)");
        }
        if (err == error.PaddingZeroBits) {
            if (options.findings_sink) |sink| try sink.emitZeroPadding(entropy_start + br.padByteOffset(), br.padBitCount());
            br.seekToMarker();
            if (br.marker_seen) break :zero br.marker_byte;
        }
        if (!options.lenient) return error.BackendError;
        // Tolerant decoding: record the boundary fault, then take the next
        // marker (owner, 2026-11-28).
        try reportScanEnd(&br, err, entropy_start, options);
        break :zero if (br.marker_seen) br.marker_byte else null;
    };
    if (marker) |m| if (m >= 0xD0 and m <= 0xD7) {
        if (!options.lenient) return error.BackendError;
        // As in the SOF3 validator's walk (lossless_walk.zig).
        const detail = if (restart_interval == 0)
            "restart marker in a scan without a restart interval (DRI 0)"
        else if (abandoned)
            "restart marker where the scan's data should end"
        else
            "restart marker after the final MCU of the scan";
        if (options.findings_sink) |sink| try sink.emitExact(.fail, .restart_marker_unexpected, entropy_start + br.byte_pos, detail);
    };
    // Sparse damage the evidence did not stop the scan for (validate,
    // 2026-11-29): name the table when one edit explains it.
    if (options.lenient) try watch.atScanEnd(data, entropy_start, &layout, options.findings_sink);
    if (options.findings_sink) |sink| try out_of_range.report(sink, precision, pt);
    // T.81 A.4: "The output of the decoder is rescaled by multiplying by
    // 2^Pt." Prediction runs on the reduced samples above, so the rescale
    // follows the whole scan. The result is truncated to the container, as
    // libjpeg-turbo's scaler casts `(sample << Al)` to its sample type.
    const n = width * height * nc;
    if (sample_bytes == 2) {
        if (pt > 0) {
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const reduced = sampleAt(work, 2, 0, i, 0, 1, 0);
                writeSample(work, 2, 0, i, 0, 1, 0, @truncate(@as(u32, @intCast(reduced)) << pt));
            }
        }
        return work;
    }
    const out = try allocator.alloc(u8, n);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const reduced: u32 = @intCast(sampleAt(work, 2, 0, i, 0, 1, 0));
        out[i] = @truncate(reduced << pt);
    }
    allocator.free(work);
    return out;
}
