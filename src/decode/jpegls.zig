//! JPEG-LS (T.87) cleanroom decoder: the entry points (`decode`,
//! `decodeWithOptions`, `decodePlanes`), the marker walk, LSE checks, and
//! per-scan reporting and classification.
//!
//! Original scope per `docs/superpowers/specs/2026-05-16-jpegls-cleanroom-design.md`.
//! The rest lives in modules split from this file:
//! - `jpegls_markers.zig`: frame, scan and preset headers and their parsers;
//! - `jpegls_mapping.zig`: mapping tables and the point transform;
//! - `jpegls_scan.zig`: scan faults, the scan report, restarts, and the
//!   non-interleaved and line-interleaved scan decoders;
//! - `jpegls_scan_rgb.zig`: the sample-interleaved scan decoder.

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("../core/errors.zig");
const types = @import("../core/types.zig");
const codec = @import("jpegls_codec.zig");
const findings_mod = @import("findings.zig");

const Error = errors.DecodeError;
const jls_scan_rgb = @import("jpegls_scan_rgb.zig");
const jls_mapping = @import("jpegls_mapping.zig");
const jls_markers = @import("jpegls_markers.zig");
const jls_scan = @import("jpegls_scan.zig");
const jls_report = @import("jpegls_report.zig");
const jls_header = @import("jpegls_scan_header.zig");
const scan_fault = @import("scan_fault.zig");
pub const ComponentInfo = jls_markers.ComponentInfo;
pub const Derivation = jls_markers.Derivation;
pub const FrameInfo = jls_markers.FrameInfo;
const M_DNL = jls_markers.M_DNL;
const M_DRI = jls_markers.M_DRI;
const M_EOI = jls_markers.M_EOI;
const M_LSE = jls_markers.M_LSE;
const M_SOF55 = jls_markers.M_SOF55;
const M_SOI = jls_markers.M_SOI;
const M_SOS = jls_markers.M_SOS;
const MappingTable = jls_mapping.MappingTable;
const MappingTail = jls_mapping.MappingTail;
pub const Oversize = jls_markers.Oversize;
pub const PresetParams = jls_markers.PresetParams;
const ScanError = jls_report.ScanError;
pub const ScanInfo = jls_markers.ScanInfo;
const ScanReport = jls_report.ScanReport;
const applyMapping = jls_mapping.applyMapping;
const applyPointTransform = jls_mapping.applyPointTransform;
const asFault = jls_report.asFault;
const checkMapping = jls_mapping.checkMapping;
const customMaxval = jls_scan.customMaxval;
const decodeScanLine = jls_scan.decodeScanLine;
const decodeScanMono = jls_scan.decodeScanMono;
const decodeScanRgb = jls_scan_rgb.decodeScanRgb;
pub const dnlLines = jls_markers.dnlLines;
const endOfScan = jls_markers.endOfScan;
const faultFinding = jls_report.faultFinding;
pub const oversizeDimensions = jls_markers.oversizeDimensions;
const parseLse = jls_markers.parseLse;
const parseMapping = jls_mapping.parseMapping;
const parseOversize = jls_markers.parseOversize;
const parseSegmentLength = jls_markers.parseSegmentLength;
const parseSof55 = jls_markers.parseSof55;
const parseSos = jls_markers.parseSos;
const subsampled = jls_markers.subsampled;

/// Which T.87 C.2.4.1.1 (Table C.1) constraint an LSE ID 1 breaks, if any,
/// for frame precision `P` and the scan's NEAR. Zero fields are defaults.
const LseConstraint = enum { maxval, thresholds, reset };

fn lseViolation(preset: PresetParams, P: u8, near: u32) ?LseConstraint {
    const bit_max: u32 = (@as(u32, 1) << @intCast(P)) - 1;
    if (preset.MAXVAL != 0 and (preset.MAXVAL < 1 or preset.MAXVAL > bit_max)) return .maxval;
    const maxval: u32 = if (preset.MAXVAL != 0) preset.MAXVAL else bit_max;
    var defaults: codec.ScanState = undefined;
    defaults.reset(P, near);
    defaults.MAXVAL = maxval;
    defaults.setDefaultThresholds();
    if (preset.T1 != 0 and (preset.T1 < near + 1 or preset.T1 > maxval)) return .thresholds;
    const t1 = if (preset.T1 != 0) preset.T1 else defaults.T1;
    if (preset.T2 != 0 and (preset.T2 < t1 or preset.T2 > maxval)) return .thresholds;
    const t2 = if (preset.T2 != 0) preset.T2 else defaults.T2;
    if (preset.T3 != 0 and (preset.T3 < t2 or preset.T3 > maxval)) return .thresholds;
    if (preset.RESET != 0 and (preset.RESET < 3 or preset.RESET > @max(255, maxval))) return .reset;
    return null;
}

/// Interleave the ILV 0 component planes into one raster image. The
/// planes stay owned by the caller.
fn interleavePlanes(allocator: Allocator, frame: *const FrameInfo, planes: *const [4]?types.Image) Error!types.Image {
    const nc: usize = frame.num_components;
    const bytes: usize = if (frame.P <= 8) 1 else 2;
    const samples: usize = @as(usize, frame.width) * frame.height;
    const pixels = try allocator.alloc(u8, samples * nc * bytes);
    errdefer allocator.free(pixels);
    // A component whose scan was skipped is zero.
    for (planes[0..nc]) |plane| if (plane == null) {
        @memset(pixels, 0);
        break;
    };
    for (0..nc) |c| {
        const plane = (planes[c] orelse continue).pixels;
        for (0..samples) |i| {
            @memcpy(pixels[(i * nc + c) * bytes ..][0..bytes], plane[i * bytes ..][0..bytes]);
        }
    }
    return .{
        .pixels = pixels,
        .width = frame.width,
        .height = frame.height,
        .channels = @intCast(nc),
        .bits_per_sample = frame.P,
        .source_color_space = .rgb,
        .layout = .rgb,
    };
}

/// Decode one scan, reporting its faults and any read past the entropy data
/// to `sink` at offsets in `data` (the scan's entropy data starts at `start`).
fn decodeScanReported(
    allocator: Allocator,
    data: []const u8,
    start: usize,
    frame: *const FrameInfo,
    scan: *const ScanInfo,
    preset: *const PresetParams,
    sink: ?*findings_mod.FindingsSink,
    lenient: bool,
) Error!types.Image {
    var report: ScanReport = .{ .sink = sink, .base = start, .lenient = lenient };
    const entropy = data[start..];
    const result: ScanError!types.Image = if (frame.num_components == 1 or scan.ILV == 0)
        // ILV is irrelevant for single-component scans (T.87 A.2): the
        // line, sample and none layouts are the same bitstream. An ILV 0
        // scan of a multi-component frame codes one component the same way.
        decodeScanMono(allocator, entropy, frame, scan, preset, &report)
    else if (frame.num_components == 3 and scan.ILV == 2)
        decodeScanRgb(allocator, entropy, frame, scan, preset, &report)
    else if (frame.num_components >= 2 and scan.ILV == 1)
        decodeScanLine(allocator, entropy, frame, scan, preset, &report)
    else
        error.NotImplemented;
    var image = result catch |err| {
        const fault = asFault(err) orelse return @errorCast(err);
        if (sink) |s| {
            // Zero bits supplied past the entropy data make invalid codes;
            // the cause then is the data ending early, not the code.
            if (report.starved) {
                try report.starvation(s, data.len);
            } else {
                const finding = faultFinding(fault);
                s.emitExact(.fail, finding.code, @intCast(start + report.fault_at), finding.detail) catch return error.OutOfMemory;
            }
        }
        return error.BackendError;
    };
    errdefer image.deinit(allocator);
    // Reads past the entropy data got zero bits, as T.81 decoders recover.
    if (report.starved and !report.starvation_reported) if (sink) |s| try report.starvation(s, data.len);
    return image;
}

/// Caller-supplied knobs. Mirrors `baseline.DecodeOptions` shape so the
/// dispatcher can pass through a `FindingsSink` and `lenient` uniformly.
/// Entropy decode never early-returns on `marker_seen`: the codec consumes
/// a fixed sample count and gets zero-padded bits past the end (T.87
/// A.5.3), which `ScanReport` reports as truncation.
pub const DecodeOptions = struct {
    findings_sink: ?*findings_mod.FindingsSink = null,
    /// Apply mapping tables to the output (T.87 clause 7). Validation
    /// passes false: the table indices are what the scan codes, and the
    /// checks do not depend on how entries map to samples.
    map_samples: bool = true,
    /// Receives each component plane at its own size when the frame's
    /// components have unequal sizes (subsampling, T.81 A.1.1); the
    /// returned image is then empty. Without it such frames are
    /// NotImplemented: one raster cannot hold them. The caller frees the
    /// planes.
    planes: ?*[4]?types.Image = null,
    /// Tolerant decoding (owner, 2026-11-28: keep going): a fault inside a
    /// scan's data records its finding and abandons only the rest of that
    /// restart interval, or of the scan without restarts, whose samples are
    /// predicted from their neighbors (`jpegls_report.Tolerance`); decoding
    /// resumes after the next RSTm. False: the first fault stops the decode.
    lenient: bool = false,
    /// SOS marker offsets of scans whose headers the marker walk reported
    /// invalid (validate, 2026-11-29). They are skipped without a second
    /// finding, and the other scans decode; a skipped component is zero.
    skip_scans: []const u64 = &.{},
};

/// The first header fault of the scan whose length field is at `pos`
/// (`jpegls_scan_header`), with the components that earlier ILV 0 scans
/// decoded counted as coded.
fn headerFault(data: []const u8, pos: usize, frame: *const FrameInfo, planes: *const [4]?types.Image) ?jls_header.Fault {
    var declared = [_]bool{false} ** 256;
    var coded = [_]bool{false} ** 256;
    for (frame.components[0..frame.num_components], 0..) |c, ci| {
        declared[c.id] = true;
        if (planes[ci] != null) coded[c.id] = true;
    }
    return jls_header.diagnose(data, pos, .{ .nf = frame.num_components, .declared = &declared, .coded = &coded }, true);
}

/// The error a skipped scan's header would have stopped a decode with.
fn sosError(data: []const u8, pos: usize, frame: *const FrameInfo) Error {
    var f = frame.*;
    _ = parseSos(data, pos, &f) catch |err| return err;
    return error.InvalidMarker;
}

/// The frame's end after skipped scans: the planes that ILV 0 scans
/// decoded, with each skipped component zero; with none decoded, the first
/// skipped scan's error stands.
fn afterSkips(allocator: Allocator, frame: *const FrameInfo, planes: *const [4]?types.Image, planes_done: usize, err: Error) Error!types.Image {
    if (planes_done == 0) return err;
    return interleavePlanes(allocator, frame, planes);
}

/// Every component plane at its own size: subsampled frames decode into
/// planes, others are de-interleaved. The caller frees each plane.
pub fn decodePlanes(allocator: Allocator, data: []const u8) Error![4]?types.Image {
    var planes: [4]?types.Image = .{ null, null, null, null };
    errdefer for (&planes) |*plane| if (plane.*) |*image| image.deinit(allocator);
    var image = try decodeWithOptions(allocator, data, .{ .planes = &planes });
    defer image.deinit(allocator);
    for (planes) |plane| if (plane != null) return planes;
    const nc: usize = image.channels;
    const bps: usize = if (image.bits_per_sample <= 8) 1 else 2;
    const samples: usize = @as(usize, image.width) * image.height;
    for (0..nc) |c| {
        const pixels = try allocator.alloc(u8, samples * bps);
        for (0..samples) |i| @memcpy(pixels[i * bps ..][0..bps], image.pixels[(i * nc + c) * bps ..][0..bps]);
        planes[c] = .{
            .pixels = pixels,
            .width = image.width,
            .height = image.height,
            .channels = 1,
            .bits_per_sample = image.bits_per_sample,
            .source_color_space = .grayscale,
            .layout = .grayscale,
        };
    }
    return planes;
}

/// Default-options entry — null sink, silent tolerance.
pub fn decode(allocator: Allocator, data: []const u8) Error!types.Image {
    return decodeWithOptions(allocator, data, .{});
}

/// Same as `decode` but accepts a `DecodeOptions`. Currently the only
/// honored knob is `findings_sink`: when non-null, the cleanroom emits
/// a `Finding(.warn, .extraneous_bytes_before_marker)` for each gap of
/// non-0xFF bytes the marker walker silently skips.
pub fn decodeWithOptions(
    allocator: Allocator,
    data: []const u8,
    options: DecodeOptions,
) Error!types.Image {
    if (data.len < 4) return error.TruncatedStream;
    if (data[0] != 0xFF or data[1] != M_SOI) return error.InvalidMarker;

    var pos: usize = 2;
    var frame: ?FrameInfo = null;
    // LSE preset-parameter overrides — applied during scan init in §2.
    var preset: PresetParams = .{};
    // Lines per restart interval from DRI; 0 = no restart markers.
    var restart_interval: u32 = 0;
    // Offset of the last LSE marker, for finding 121.
    var lse_at: ?usize = null;
    // Frame dimensions from an LSE ID 4, applied at the first scan.
    var oversize: ?Oversize = null;
    // ILV 0 component planes, decoded one scan at a time.
    var planes: [4]?types.Image = .{ null, null, null, null };
    var planes_done: usize = 0;
    defer for (&planes) |*plane| if (plane.*) |*image| image.deinit(allocator);
    // Mapping tables by TID (T.87 C.2.4.1.2-3).
    var tables: [256]?MappingTable = @splat(null);
    defer for (&tables) |*slot| if (slot.*) |*table| table.bytes.deinit(allocator);
    var mapping_tail: ?MappingTail = null;
    // The first skipped scan's error, once a scan has been skipped.
    var skip_err: ?Error = null;

    while (pos + 1 < data.len) {
        const skip_start = pos;
        while (pos < data.len and data[pos] != 0xFF) pos += 1;
        if (pos > skip_start) {
            if (options.findings_sink) |sink| {
                var buf: [96]u8 = undefined;
                const next_marker: u8 = if (pos + 1 < data.len) data[pos + 1] else 0;
                const detail = std.fmt.bufPrint(&buf,
                    "Corrupt JPEG data: {d} extraneous bytes before marker 0x{x:0>2}",
                    .{ pos - skip_start, next_marker }) catch buf[0..0];
                sink.emit(.warn, .extraneous_bytes_before_marker,
                    @intCast(skip_start), detail) catch return error.OutOfMemory;
            }
        }
        if (pos + 1 >= data.len) return error.TruncatedStream;
        while (pos + 1 < data.len and data[pos + 1] == 0xFF) pos += 1;
        if (pos + 1 >= data.len) return error.TruncatedStream;
        const marker = data[pos + 1];
        pos += 2;
        switch (marker) {
            M_EOI => {
                if (skip_err) |err| return afterSkips(allocator, &frame.?, &planes, planes_done, err);
                return error.TruncatedStream; // EOI before SOS — malformed
            },
            // T.81 SOFn markers — this isn't a JPEG-LS bitstream.
            // Bail out so the dispatcher tries the next path.
            0xC0...0xC3, 0xC5...0xCB, 0xCD...0xCF => return error.NotImplemented,
            M_SOF55 => {
                frame = try parseSof55(data, pos);
                if (frame.?.P < 2 or frame.?.P > 16) return error.UnsupportedPrecision;
                if (frame.?.num_components != 1 and frame.?.num_components != 3)
                    return error.NotImplemented;
                // Sampling factors divide plane sizes (T.81 A.1.1).
                for (frame.?.components[0..frame.?.num_components]) |c| {
                    if (c.h_factor == 0 or c.v_factor == 0) return error.InvalidMarker;
                }
                // Subsampled components (T.87 conformance t8sse0/3) have
                // their own plane sizes, which one raster cannot hold.
                if (subsampled(&frame.?) and options.planes == null) return error.NotImplemented;
                pos += parseSegmentLength(data, pos);
            },
            M_LSE => {
                if (pos + 2 < data.len and data[pos + 2] == 4) {
                    oversize = try parseOversize(data, pos);
                    pos += parseSegmentLength(data, pos);
                    continue;
                }
                if (pos + 2 < data.len and (data[pos + 2] == 2 or data[pos + 2] == 3)) {
                    try parseMapping(allocator, data, pos, &tables, &mapping_tail, options.findings_sink);
                    pos += parseSegmentLength(data, pos);
                    continue;
                }
                if (pos + 2 < data.len and data[pos + 2] == 1) lse_at = pos - 2;
                try parseLse(data, pos, &preset);
                pos += parseSegmentLength(data, pos);
            },
            M_DRI => {
                // T.87 C.2.5: Ri in 2, 3 or 4 bytes (Lr = 4, 5 or 6), lines
                // per restart interval; 0 disables restarts.
                const seg_len = parseSegmentLength(data, pos);
                if (seg_len < 4 or seg_len > 6 or pos + seg_len > data.len) return error.InvalidMarker;
                restart_interval = 0;
                for (data[pos + 2 .. pos + seg_len]) |byte| restart_interval = (restart_interval << 8) | byte;
                pos += seg_len;
            },
            M_DNL => {
                // Define Number of Lines (T.87 §B.2.5). Rarely used.
                pos += parseSegmentLength(data, pos);
            },
            M_SOS => {
                if (frame == null) return error.InvalidMarker;
                // CharLS's rule for LSE ID 4: it fills a dimension the SOF left
                // at 0, and a nonzero SOF value beside a nonzero LSE value
                // contradicts it.
                if (oversize) |o| {
                    if (o.height != 0) {
                        if (frame.?.height != 0) return error.InvalidMarker;
                        frame.?.height = o.height;
                    }
                    if (o.width != 0) {
                        if (frame.?.width != 0) return error.InvalidMarker;
                        frame.?.width = o.width;
                    }
                    oversize = null;
                }
                if (frame.?.width == 0) return error.InvalidMarker;
                // T.87 C.2.2: a Y = 0 that no LSE ID 4 filled comes from a
                // DNL immediately following the first scan.
                if (frame.?.height == 0) frame.?.height = dnlLines(data, pos - 2) orelse return error.InvalidMarker;
                // A scan with an invalid header (validate, 2026-11-29): one
                // the walk listed is skipped silently, since the walk
                // reported it; a tolerant decode records the fault itself.
                // Either way the other scans decode.
                const listed = std.mem.indexOfScalar(u64, options.skip_scans, pos - 2) != null;
                const fault = if (options.lenient and !listed) headerFault(data, pos, &frame.?, &planes) else null;
                if (listed or fault != null) {
                    if (fault) |*f| scan_fault.emit(options.findings_sink, f) catch return error.OutOfMemory;
                    if (skip_err == null) skip_err = sosError(data, pos, &frame.?);
                    pos = jls_header.skipScan(data, pos) orelse data.len;
                    continue;
                }
                var scan = try parseSos(data, pos, &frame.?);
                scan.restart_interval = restart_interval;
                pos += parseSegmentLength(data, pos);
                if (scan.ILV > 2) return error.NotImplemented;
                if (lse_at) |at| if (lseViolation(preset, frame.?.P, scan.NEAR)) |which| {
                    if (options.findings_sink) |sink| sink.emitExact(.fail, .jpegls_context_table_invalid, @intCast(at), @tagName(which)) catch return error.OutOfMemory;
                    return error.BackendError;
                };
                if (scan.mapping_table) checkMapping(&scan, &tables, preset, frame.?.P, options.findings_sink) catch |err| {
                    // Tolerant decoding (owner, 2026-11-28): the scan's
                    // samples still decode. With the fault recorded, they
                    // stay unmapped (the indices the scan codes), for every
                    // component of the scan; no table is consulted.
                    if (!options.lenient or err != error.BackendError) return err;
                    scan.mapping_table = false;
                };
                if (subsampled(&frame.?)) {
                    // T.87 C.2.3: sample interleave only for components of
                    // equal size; otherwise the scan has no specified decode
                    // (FAIL 129, validate ruling 2026-11-22).
                    if (scan.ILV == 2) {
                        if (options.findings_sink) |sink| {
                            var buf: [160]u8 = undefined;
                            var len: usize = (std.fmt.bufPrint(&buf, "ILV 2 across components of unequal size (T.87 C.2.3); Hi x Vi:", .{}) catch unreachable).len;
                            for (scan.comp_indices[0..scan.num_components]) |fc| {
                                const c = frame.?.components[fc];
                                len += (std.fmt.bufPrint(buf[len..], " {d}x{d}", .{ c.h_factor, c.v_factor }) catch break).len;
                            }
                            // The ILV byte precedes Al:Ah in the SOS.
                            sink.emitExact(.fail, .jpegls_sample_interleave_subsampled, @intCast(scan.al_at - 1), buf[0..len]) catch return error.OutOfMemory;
                        }
                        return error.BackendError;
                    }
                    // Only line interleave is modeled for unequal planes:
                    // ILV 0, restarts, the point transform, mapping tables
                    // and the dual MAXVAL decode are not.
                    if (scan.ILV != 1 or scan.restart_interval != 0 or scan.pt != 0 or scan.mapping_table or
                        customMaxval(preset, frame.?.P)) return error.NotImplemented;
                    scan.planes_out = options.planes;
                }
                if (frame.?.num_components > 1 and scan.ILV == 0) {
                    // T.87 A.2: ILV 0 codes each component in its own scan.
                    if (scan.num_components != 1) return error.InvalidMarker;
                    const ci = scan.comp_indices[0];
                    if (planes[ci] != null) return error.InvalidMarker;
                    planes[ci] = try decodeScanChecked(allocator, data, pos, &frame.?, &scan, &preset, lse_at, options.findings_sink, options.lenient);
                    try applyPointTransform(&planes[ci].?, &frame.?, &scan, options.findings_sink);
                    if (options.map_samples) try applyMapping(&planes[ci].?, &scan, &tables);
                    planes_done += 1;
                    if (planes_done == frame.?.num_components) return interleavePlanes(allocator, &frame.?, &planes);
                    pos = endOfScan(data, pos) orelse return error.TruncatedStream;
                    continue;
                }
                var image = try decodeScanChecked(allocator, data, pos, &frame.?, &scan, &preset, lse_at, options.findings_sink, options.lenient);
                errdefer image.deinit(allocator);
                try applyPointTransform(&image, &frame.?, &scan, options.findings_sink);
                if (options.map_samples) try applyMapping(&image, &scan, &tables);
                return image;
            },
            // Standalone markers we can skip safely (RST, TEM, SOI/EOI
            // shouldn't appear here; treat as no-op).
            0x01, 0xD0...0xD7, M_SOI => continue,
            // Length-prefixed (APPn, COM, etc.) — skip payload.
            else => pos += parseSegmentLength(data, pos),
        }
    }
    if (skip_err) |err| return afterSkips(allocator, &frame.?, &planes, planes_done, err);
    return error.TruncatedStream;
}

/// LSE layout (T.87 §C.2.4). First byte after the length is the
/// subtype `ID`. Only ID 1 (preset coding parameters) is applied. IDs 2
/// and 3 (mapping table specification and continuation) and ID 4
/// (oversize image dimensions) are not handled yet; see
/// docs/plan_context/t81-t87-gap-inventory-2026-11-21.md.
/// Scan state for frame precision `P`, with any LSE ID 1 threshold and
/// RESET overrides; a zero field keeps its default (T.87 C.2.4.1.1). A
/// custom MAXVAL is refused before this point (see `customMaxval`).
/// T.87 A.2.1 derives RANGE, qbpp, bpp and LIMIT from the MAXVAL in
/// force, so an LSE ID 1 MAXVAL below 2^P - 1 changes the coding. CharLS
/// 3.0 codes such scans from 2^P - 1 instead, and a spec decode of its
/// output silently yields other samples. Validate's ruling (2026-11-22):
/// decode both ways and classify by which decodes finish with no finding.
///   both:        the A.2.1 image, plus INFO 127 `also_charls` (samples
///                may differ between decoders);
///   A.2.1 only:  the A.2.1 image;
///   CharLS only: INFO 127 `only_charls` and NotImplemented (unsupported),
///                until a known-defect admission;
///   neither:     the A.2.1 decode's findings and outcome.
fn decodeScanChecked(
    allocator: Allocator,
    data: []const u8,
    start: usize,
    frame: *const FrameInfo,
    scan: *const ScanInfo,
    preset: *const PresetParams,
    lse_at: ?usize,
    sink: ?*findings_mod.FindingsSink,
    lenient: bool,
) Error!types.Image {
    if (!customMaxval(preset.*, frame.P)) return decodeScanReported(allocator, data, start, frame, scan, preset, sink, lenient);

    var spec_sink = findings_mod.FindingsSink.init(allocator);
    defer spec_sink.deinit();
    var spec_scan = scan.*;
    spec_scan.derivation = .spec;
    var spec_err: ?Error = null;
    var spec_image: ?types.Image = decodeScanReported(allocator, data, start, frame, &spec_scan, preset, &spec_sink, lenient) catch |err| switch (err) {
        error.OutOfMemory, error.NotImplemented => return err,
        else => blk: {
            spec_err = err;
            break :blk null;
        },
    };
    errdefer if (spec_image) |*image| image.deinit(allocator);

    var charls_sink = findings_mod.FindingsSink.init(allocator);
    defer charls_sink.deinit();
    var charls_scan = scan.*;
    charls_scan.derivation = .charls;
    const charls_clean = if (decodeScanReported(allocator, data, start, frame, &charls_scan, preset, &charls_sink, lenient)) |image| blk: {
        var owned = image;
        owned.deinit(allocator);
        break :blk charls_sink.items().len == 0;
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => false,
    };
    const spec_clean = spec_image != null and spec_sink.items().len == 0;

    if (spec_clean) {
        if (charls_clean) try emitDerivation(sink, lse_at, "also_charls: the scan also decodes cleanly under CharLS 3.0's RANGE-from-P coding; decoders may give different samples");
        return spec_image.?;
    }
    if (charls_clean) {
        try emitDerivation(sink, lse_at, "only_charls: the scan decodes only under CharLS 3.0's RANGE-from-P coding of an LSE MAXVAL below 2^P - 1 (T.87 A.2.1 derives RANGE from MAXVAL)");
        if (spec_image) |*image| image.deinit(allocator);
        spec_image = null;
        return error.NotImplemented;
    }
    if (sink) |s| for (spec_sink.items()) |f| {
        if (f.offset_is_exact)
            s.emitExact(f.severity, f.code, f.offset.?, f.detail) catch return error.OutOfMemory
        else
            s.emit(f.severity, f.code, f.offset, f.detail) catch return error.OutOfMemory;
    };
    if (spec_image) |image| return image;
    return spec_err.?;
}

fn emitDerivation(sink: ?*findings_mod.FindingsSink, lse_at: ?usize, detail: []const u8) Error!void {
    const s = sink orelse return;
    if (lse_at) |at|
        s.emitExact(.info, .jpegls_maxval_derivation, @intCast(at), detail) catch return error.OutOfMemory
    else
        s.emit(.info, .jpegls_maxval_derivation, null, detail) catch return error.OutOfMemory;
}

// Force-import the codec module so its inline tests run if this is the
// test root (not necessary for the jpegls module's own tests; harmless).
comptime {
    _ = codec;
}



// The modules split out of this file carry their own tests.
test {
    _ = jls_header;
    _ = jls_markers;
    _ = jls_mapping;
    _ = jls_scan;
    _ = jls_scan_rgb;
    _ = jls_report;
}
