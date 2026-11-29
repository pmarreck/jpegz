//! JPEG-LS (T.87) frame, scan and preset headers: the marker codes, the
//! SOF55, LSE and SOS parsers, DNL and scan-end probes, and plane geometry.

const std = @import("std");
const errors = @import("../core/errors.zig");
const types = @import("../core/types.zig");
const Error = errors.DecodeError;

/// Offset of the marker that ends the entropy data starting at `start`:
/// the first FF followed by a byte of 0x80 or more that is not an RSTm
/// (T.87 A.1.3 bit stuffing keeps every other FF below 0x80).
/// T.87 C.2.2: Y = 0 may be defined "in a DNL marker immediately following
/// the first scan". Walk from `start` to the first SOS, skip its entropy
/// data (T.87 bit stuffing, RSTm and FF fill), and return NL from a DNL
/// there (Ld = 4, NL > 0), or null.
pub fn dnlLines(data: []const u8, start: usize) ?u16 {
    var pos = start;
    while (true) {
        while (pos < data.len and data[pos] != 0xFF) pos += 1;
        while (pos + 1 < data.len and data[pos + 1] == 0xFF) pos += 1;
        if (pos + 1 >= data.len) return null;
        const marker = data[pos + 1];
        pos += 2;
        switch (marker) {
            0x01, 0xD0...0xD7 => continue,
            0x00, 0xD8, 0xD9, 0xF7 => return null,
            else => {},
        }
        if (pos + 1 >= data.len) return null;
        const len = parseSegmentLength(data, pos);
        if (len < 2) return null;
        pos += len;
        if (marker == M_SOS) break;
    }
    const at = endOfScan(data, pos) orelse return null;
    if (data[at + 1] != 0xDC or at + 5 >= data.len) return null;
    if (parseSegmentLength(data, at + 2) != 4) return null;
    const lines = (@as(u16, data[at + 4]) << 8) | data[at + 5];
    return if (lines == 0) null else lines;
}

pub fn endOfScan(data: []const u8, start: usize) ?usize {
    var i = start;
    while (i + 1 < data.len) : (i += 1) {
        if (data[i] != 0xFF) continue;
        const next = data[i + 1];
        if (next < 0x80 or next == 0xFF) continue;
        if (next >= 0xD0 and next <= 0xD7) {
            i += 1;
            continue;
        }
        return i;
    }
    return null;
}

// T.87 marker bytes (those that differ from T.81 are noted).
pub const M_SOI: u8 = 0xD8;
pub const M_SOF55: u8 = 0xF7; // T.87 §C.2.2 — the only SOF used by JPEG-LS
pub const M_LSE: u8 = 0xF8; // T.87 Table C.1, §C.2.4 — JPEG-LS preset parameters (LSE)
pub const M_SOS: u8 = 0xDA;
pub const M_EOI: u8 = 0xD9;
pub const M_DRI: u8 = 0xDD; // optional, T.81-compatible
pub const M_COM: u8 = 0xFE;
pub const M_DNL: u8 = 0xDC; // Define Number of Lines (rare)

/// Frame info parsed from SOF55.
pub const FrameInfo = struct {
    /// Precision in bits per sample (1..16, typically 8/12/16).
    P: u8,
    /// u32: an LSE ID 4 (T.87 C.2.4.1.4) can give sizes above 65535.
    height: u32,
    width: u32,
    /// Number of components (1 or 3 in v1 scope).
    num_components: u8,
    components: [4]ComponentInfo,
};

pub const ComponentInfo = struct {
    id: u8,
    h_factor: u4,
    v_factor: u4,
    /// `Tqi` byte from SOF55 — reserved, must be 0.
    qt_index: u8,
};

/// Scan-specific parameters from SOS.
pub const ScanInfo = struct {
    num_components: u8,
    comp_indices: [4]usize,
    /// Near-lossless tolerance from SOS (T.87 §C.2.3 byte). 0 = lossless.
    NEAR: u8,
    /// Interleave mode (0 = none/planar, 1 = line, 2 = sample). v1
    /// supports 0 and 2 once §2 ships.
    ILV: u8,
    /// Lines per restart interval (DRI); 0 = none. Set by the caller of
    /// `parseSos` from the most recent DRI.
    restart_interval: u32 = 0,
    /// Some component selects a mapping table (Tdi != 0, T.87 C.2.3 and
    /// C.2.4.1.2): its decoded values are table indices, not samples.
    mapping_table: bool = false,
    /// Which MAXVAL drives RANGE, qbpp, bpp and LIMIT (see `Derivation`).
    derivation: Derivation = .spec,
    /// Point transform Pt (SOS Al, T.87 4.3.2): output samples are Rx << Pt.
    pt: u4 = 0,
    /// Offset of the SOS Al:Ah byte, for finding 128.
    al_at: usize = 0,
    /// Where line-interleaved components of unequal plane size go (see
    /// `DecodeOptions.planes`); null refuses them.
    planes_out: ?*[4]?types.Image = null,
    /// Mapping table selector Tmi per scan component, and its byte offset
    /// (T.87 C.2.3); 0 selects no table.
    tmi: [4]u8 = .{ 0, 0, 0, 0 },
    tmi_at: [4]usize = .{ 0, 0, 0, 0 },
};

/// `spec`: T.87 A.2.1, from the MAXVAL in force. `charls`: CharLS 3.0's
/// coding of an LSE ID 1 MAXVAL below 2^P - 1, from 2^P - 1 regardless
/// (the LSE MAXVAL still sets the default thresholds). Only
/// `decodeScanChecked` selects `charls`, to classify such scans.
pub const Derivation = enum { spec, charls };

pub const PlaneDims = struct { w: u32, h: u32 };

pub fn maxFactors(frame: *const FrameInfo) struct { h: u32, v: u32 } {
    var h: u32 = 1;
    var v: u32 = 1;
    for (frame.components[0..frame.num_components]) |c| {
        h = @max(h, c.h_factor);
        v = @max(v, c.v_factor);
    }
    return .{ .h = h, .v = v };
}

/// Plane size of frame component `c` (T.87 C.2.2 with T.81 A.1.1):
/// ceil(X * Hi / Hmax) by ceil(Y * Vi / Vmax).
pub fn planeDims(frame: *const FrameInfo, c: usize) PlaneDims {
    const max = maxFactors(frame);
    const comp = frame.components[c];
    return .{
        .w = @intCast(std.math.divCeil(u64, @as(u64, frame.width) * comp.h_factor, max.h) catch unreachable),
        .h = @intCast(std.math.divCeil(u64, @as(u64, frame.height) * comp.v_factor, max.v) catch unreachable),
    };
}

pub fn subsampled(frame: *const FrameInfo) bool {
    for (frame.components[1..frame.num_components]) |c| {
        if (c.h_factor != frame.components[0].h_factor or c.v_factor != frame.components[0].v_factor) return true;
    }
    return false;
}

/// Preset coding parameters from LSE subtype 4. Defaults are the
/// T.87 §C.2.4.1.1 baselines, applied lazily by `ScanState.reset`
/// when none are explicitly set.
pub const PresetParams = struct {
    /// 0 means "use the spec default for the bpp" — handled inside
    /// ScanState. Otherwise the encoder-supplied override.
    MAXVAL: u32 = 0,
    T1: u32 = 0,
    T2: u32 = 0,
    T3: u32 = 0,
    RESET: u32 = 0,
};

pub const parseSegmentLength = @import("segment.zig").parseSegmentLength;

/// SOF55 layout (T.87 §C.2.2):
///   FF F7 [Lf:2] [P:1] [Y:2] [X:2] [Nf:1] { [Ci:1] [Hi:1:Vi:1] [Tqi:1] }*Nf
pub fn parseSof55(data: []const u8, pos: usize) Error!FrameInfo {
    const seg_len = parseSegmentLength(data, pos);
    if (seg_len < 8 or pos + seg_len > data.len) return error.TruncatedStream;
    var fi: FrameInfo = undefined;
    fi.P = data[pos + 2];
    fi.height = (@as(u16, data[pos + 3]) << 8) | data[pos + 4];
    fi.width = (@as(u16, data[pos + 5]) << 8) | data[pos + 6];
    fi.num_components = data[pos + 7];
    if (fi.num_components == 0 or fi.num_components > 4) return error.InvalidMarker;
    if (seg_len < 8 + @as(usize, fi.num_components) * 3) return error.TruncatedStream;
    var i: usize = 0;
    while (i < fi.num_components) : (i += 1) {
        const off = pos + 8 + i * 3;
        fi.components[i] = .{
            .id = data[off],
            .h_factor = @intCast(data[off + 1] >> 4),
            .v_factor = @intCast(data[off + 1] & 0x0F),
            .qt_index = data[off + 2],
        };
    }
    return fi;
}

/// Image dimensions from an LSE ID 4 (T.87 C.2.4.1.4); 0 leaves the SOF
/// value in place.
pub const Oversize = struct { height: u32, width: u32 };

/// Parse an LSE ID 4 at `pos` (its length field): Wxy in 2..4, then Ye
/// and Xe in Wxy bytes each.
pub fn parseOversize(data: []const u8, pos: usize) Error!Oversize {
    const seg_len = parseSegmentLength(data, pos);
    if (seg_len < 4 or pos + seg_len > data.len) return error.TruncatedStream;
    const wxy: usize = data[pos + 3];
    if (wxy < 2 or wxy > 4 or seg_len != 4 + 2 * wxy) return error.InvalidMarker;
    var ye: u32 = 0;
    var xe: u32 = 0;
    for (data[pos + 4 .. pos + 4 + wxy]) |byte| ye = (ye << 8) | byte;
    for (data[pos + 4 + wxy .. pos + 4 + 2 * wxy]) |byte| xe = (xe << 8) | byte;
    return .{ .height = ye, .width = xe };
}

/// The last well-formed LSE ID 4 before the first scan, for a marker walk
/// that needs the frame size without decoding (the validator).
pub fn oversizeDimensions(data: []const u8) ?Oversize {
    var pos: usize = 2;
    var found: ?Oversize = null;
    while (pos + 3 < data.len) {
        if (data[pos] != 0xFF or data[pos + 1] == 0xFF) {
            pos += 1;
            continue;
        }
        const marker = data[pos + 1];
        if (marker == M_SOS or marker == M_EOI) break;
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD8)) {
            pos += 2;
            continue;
        }
        const len = parseSegmentLength(data, pos + 2);
        if (len < 2) break;
        if (marker == M_LSE and len >= 3 and pos + 4 < data.len and data[pos + 4] == 4) {
            found = parseOversize(data, pos + 2) catch null;
        }
        pos += 2 + len;
    }
    return found;
}

pub fn parseLse(data: []const u8, pos: usize, out: *PresetParams) Error!void {
    const seg_len = parseSegmentLength(data, pos);
    if (seg_len < 3 or pos + seg_len > data.len) return error.TruncatedStream;
    const id = data[pos + 2];
    if (id != 1) return; // mapping tables — silently skip
    if (seg_len < 13) return error.InvalidMarker;
    out.MAXVAL = (@as(u32, data[pos + 3]) << 8) | data[pos + 4];
    out.T1 = (@as(u32, data[pos + 5]) << 8) | data[pos + 6];
    out.T2 = (@as(u32, data[pos + 7]) << 8) | data[pos + 8];
    out.T3 = (@as(u32, data[pos + 9]) << 8) | data[pos + 10];
    out.RESET = (@as(u32, data[pos + 11]) << 8) | data[pos + 12];
}

/// SOS layout (T.87 §C.2.3):
///   FF DA [Ls:2] [Ns:1] { [Csi:1] [Tdi:1] }*Ns [NEAR:1] [ILV:1] [Al:Ah:1]
pub fn parseSos(data: []const u8, pos: usize, frame: *FrameInfo) Error!ScanInfo {
    const seg_len = parseSegmentLength(data, pos);
    if (seg_len < 6 or pos + seg_len > data.len) return error.TruncatedStream;
    var info: ScanInfo = undefined;
    info.restart_interval = 0;
    info.mapping_table = false;
    info.derivation = .spec;
    info.tmi = .{ 0, 0, 0, 0 };
    info.planes_out = null;
    info.tmi_at = .{ 0, 0, 0, 0 };
    info.num_components = data[pos + 2];
    if (info.num_components == 0 or info.num_components > 4) return error.InvalidMarker;
    var i: usize = 0;
    while (i < info.num_components) : (i += 1) {
        const off = pos + 3 + i * 2;
        const cs = data[off];
        // The second byte is Tmi, the mapping table selector (0 = none).
        info.tmi[i] = data[off + 1];
        info.tmi_at[i] = off + 1;
        if (data[off + 1] != 0) info.mapping_table = true;
        // Locate the matching frame component by ID.
        var found: bool = false;
        var j: usize = 0;
        while (j < frame.num_components) : (j += 1) {
            if (frame.components[j].id == cs) {
                info.comp_indices[i] = j;
                found = true;
                break;
            }
        }
        if (!found) return error.InvalidMarker;
    }
    const tail = pos + 3 + info.num_components * 2;
    if (tail + 2 >= pos + seg_len) return error.InvalidMarker;
    info.NEAR = data[tail];
    info.ILV = data[tail + 1];
    // Al is the point transform Pt (T.87 C.2.3); Ah is ignored.
    info.pt = @truncate(data[tail + 2]);
    info.al_at = tail + 2;
    return info;
}

// ── Inline tests ─────────────────────────────────────────────────

test "parseSof55: minimal grayscale 8-bit header" {
    // Construct a minimal SOF55 in-place: 0xFF 0xF7 0x00 0x0B (Lf=11)
    // P=8 Y=0x0004 X=0x0004 Nf=1 Ci=1 Hi:Vi=0x11 Tqi=0
    const data = [_]u8{
        0xFF, 0xF7, 0x00, 0x0B, // marker + length
        8, 0x00, 0x04, 0x00, 0x04, 1, // P, Y, X, Nf
        1, 0x11, 0, // C1, H:V, Tq
    };
    // parseSof55 expects pos pointing to the length byte (just after FFF7).
    const fi = try parseSof55(&data, 2);
    try std.testing.expectEqual(@as(u8, 8), fi.P);
    try std.testing.expectEqual(@as(u16, 4), fi.width);
    try std.testing.expectEqual(@as(u16, 4), fi.height);
    try std.testing.expectEqual(@as(u8, 1), fi.num_components);
    try std.testing.expectEqual(@as(u8, 1), fi.components[0].id);
    try std.testing.expectEqual(@as(u4, 1), fi.components[0].h_factor);
    try std.testing.expectEqual(@as(u4, 1), fi.components[0].v_factor);
}

test "parseLse: subtype 1 preset coding parameters" {
    // LSE: 0xFF 0xF8 [length=13] id=1 [MAXVAL] [T1] [T2] [T3] [RESET]
    const data = [_]u8{
        0xFF, 0xF8, 0x00, 0x0D, // marker + length=13
        1, // id = 1 (preset)
        0x00, 0xFF, // MAXVAL = 255
        0x00, 0x03, // T1 = 3
        0x00, 0x07, // T2 = 7
        0x00, 0x15, // T3 = 21
        0x00, 0x40, // RESET = 64
    };
    var preset: PresetParams = .{};
    try parseLse(&data, 2, &preset);
    try std.testing.expectEqual(@as(u32, 255), preset.MAXVAL);
    try std.testing.expectEqual(@as(u32, 3), preset.T1);
    try std.testing.expectEqual(@as(u32, 7), preset.T2);
    try std.testing.expectEqual(@as(u32, 21), preset.T3);
    try std.testing.expectEqual(@as(u32, 64), preset.RESET);
}

test "parseLse: ID 2 (mapping table specification) leaves the preset alone" {
    const data = [_]u8{
        0xFF, 0xF8, 0x00, 0x05, // marker + length=5
        2, // id = 2 (mapping table specification)
        0x42, 0x42, // arbitrary payload
    };
    var preset: PresetParams = .{};
    try parseLse(&data, 2, &preset);
    // No overrides applied.
    try std.testing.expectEqual(@as(u32, 0), preset.MAXVAL);
}

// (§1c stub test was here — superseded by the B2 fixture test in
// tests/unit/decode.zig now that §2 actually decodes the scan body.)

// ─────────────────────────────────────────────────────────────────
// Scan body — 1-component, 8 or 16-bit precision (Sessions 2 + 4).
// ─────────────────────────────────────────────────────────────────

