//! JPEG-LS (T.87) mapping tables (clause 7, LSE IDs 2 and 3) and the point
//! transform applied to decoded samples.

const std = @import("std");
const Allocator = std.mem.Allocator;
const errors = @import("../core/errors.zig");
const types = @import("../core/types.zig");
const findings_mod = @import("findings.zig");
const Error = errors.DecodeError;
const jls_markers = @import("jpegls_markers.zig");
const FrameInfo = jls_markers.FrameInfo;
const PresetParams = jls_markers.PresetParams;
const ScanInfo = jls_markers.ScanInfo;
const parseSegmentLength = jls_markers.parseSegmentLength;
const native_endian = @import("builtin").cpu.arch.endian();

/// A mapping table assembled from an LSE ID 2 and its ID 3 continuations
/// (T.87 C.2.4.1.2-3): `wt` bytes per entry, entries in ascending Rx.
pub const MappingTable = struct {
    lse_at: usize,
    wt: u8,
    bytes: std.ArrayList(u8),
};

/// The most recent mapping-table segment, for the continuation rule.
pub const MappingTail = struct { tid: u8, wt: u8, end: usize };

/// T.87 4.3.2: the decoder output is Rx * 2^Pt. A sample whose shifted
/// value exceeds 2^P - 1 has no P-bit representation: it saturates to
/// 2^P - 1 and the scan gets one FAIL 128 (validate ruling 2026-11-22) at
/// the SOS Al byte, naming the first such sample and the count.
pub fn applyPointTransform(image: *types.Image, frame: *const FrameInfo, scan: *const ScanInfo, sink: ?*findings_mod.FindingsSink) Error!void {
    if (scan.pt == 0) return;
    const max: u32 = (@as(u32, 1) << @intCast(frame.P)) - 1;
    const channels: usize = image.channels;
    const wide = frame.P > 8;
    const samples = @as(usize, image.width) * image.height * channels;
    var count: usize = 0;
    var first: usize = 0;
    var first_rx: u32 = 0;
    for (0..samples) |i| {
        // A mapped component takes no point transform (125 covers the
        // pair); 128 is for unmapped components (validate ruling).
        if (channelTmi(scan, channels, i % channels) != 0) continue;
        const rx: u32 = if (wide) std.mem.readInt(u16, image.pixels[2 * i ..][0..2], native_endian) else image.pixels[i];
        var v = rx << scan.pt;
        if (v > max) {
            if (count == 0) {
                first = i;
                first_rx = rx;
            }
            count += 1;
            v = max;
        }
        if (wide) std.mem.writeInt(u16, image.pixels[2 * i ..][0..2], @intCast(v), native_endian) else image.pixels[i] = @intCast(v);
    }
    if (count == 0) return;
    const s = sink orelse return;
    const pixel = first / channels;
    // One plane per scan for ILV 0; otherwise channels follow frame order.
    const comp = if (channels == 1) scan.comp_indices[0] else first % channels;
    var buf: [192]u8 = undefined;
    const detail = std.fmt.bufPrint(&buf, "component {d}, line {d}, column {d}: Rx {d} << Pt {d} exceeds 2^P - 1 = {d}; {d} sample(s) saturated (T.87 4.3.2)", .{
        frame.components[comp].id, pixel / image.width, pixel % image.width, first_rx, scan.pt, max, count,
    }) catch buf[0..0];
    s.emit(.fail, .jpegls_point_transform_overflow, scan.al_at, detail) catch return error.OutOfMemory;
}

/// The Tmi that applies to image channel `channel`: an ILV 0 plane is the
/// scan's one component; otherwise channels follow frame component order.
pub fn channelTmi(scan: *const ScanInfo, channels: usize, channel: usize) u8 {
    if (channels == 1) return scan.tmi[0];
    for (0..scan.num_components) |i| if (scan.comp_indices[i] == channel) return scan.tmi[i];
    return 0;
}

/// T.87 C.2.4.1.2-3: parse an LSE ID 2 (table specification) or ID 3
/// (continuation). Segment-local violations are FAIL 126 whether or not a
/// scan uses the table (validate ruling 2026-11-22).
pub fn parseMapping(
    allocator: Allocator,
    data: []const u8,
    pos: usize,
    tables: *[256]?MappingTable,
    tail: *?MappingTail,
    sink: ?*findings_mod.FindingsSink,
) Error!void {
    const seg_len = parseSegmentLength(data, pos);
    if (pos + seg_len > data.len) return error.TruncatedStream;
    const marker_at = pos - 2;
    if (seg_len < 5) return mappingFault(sink, pos, "length: Ll < 5 leaves no TID, Wt and entries (T.87 Table C.4)");
    const id = data[pos + 2];
    const tid = data[pos + 3];
    const wt = data[pos + 4];
    if (tid == 0) return mappingFault(sink, pos + 3, "tid_range: TID 0 (T.87 Table C.4: 1 to 255)");
    if (wt == 0) return mappingFault(sink, pos + 4, "wt_range: Wt 0 (T.87 Table C.4: 1 to 255)");
    const body = data[pos + 5 .. pos + seg_len];
    if (body.len == 0 or body.len % wt != 0) {
        var buf: [96]u8 = undefined;
        const detail = std.fmt.bufPrint(&buf, "length: Ll {d} is not 5 + Wt {d} * (entries) (T.87 Table C.4)", .{ seg_len, wt }) catch buf[0..0];
        return mappingFault(sink, pos, detail);
    }
    if (id == 3) {
        // C.2.4.1.3: a continuation follows an ID 2 or ID 3 segment with
        // the same TID and Wt; only FF fill may come between.
        const prev = tail.* orelse return mappingFault(sink, marker_at, "continuation: LSE ID 3 without a preceding mapping table segment (T.87 C.2.4.1.3)");
        const adjacent = prev.end <= marker_at and for (data[prev.end..marker_at]) |byte| {
            if (byte != 0xFF) break false;
        } else true;
        if (!adjacent or prev.tid != tid or prev.wt != wt)
            return mappingFault(sink, marker_at, "continuation: LSE ID 3 does not follow a mapping table segment with the same TID and Wt (T.87 C.2.4.1.3)");
        try tables[tid].?.bytes.appendSlice(allocator, body);
    } else {
        // C.2.4.1: a later specification for a TID replaces the earlier one.
        if (tables[tid]) |*old| old.bytes.deinit(allocator);
        tables[tid] = .{ .lse_at = marker_at, .wt = wt, .bytes = .empty };
        try tables[tid].?.bytes.appendSlice(allocator, body);
    }
    tail.* = .{ .tid = tid, .wt = wt, .end = pos + seg_len };
}

pub fn mappingFault(sink: ?*findings_mod.FindingsSink, offset: usize, detail: []const u8) Error {
    if (sink) |s| s.emitExact(.fail, .jpegls_mapping_table_invalid, @intCast(offset), detail) catch return error.OutOfMemory;
    return error.BackendError;
}

/// T.87 C.2.3 at a scan that selects mapping tables: Tmi with a nonzero
/// Pt is WARN 125; a Tmi naming no table is FAIL 124; a table whose entry
/// count is not MAXVAL + 1 for the MAXVAL in force is FAIL 126 `entries`
/// at its LSE marker (validate rulings 2026-11-22).
pub fn checkMapping(scan: *const ScanInfo, tables: *const [256]?MappingTable, preset: PresetParams, P: u8, sink: ?*findings_mod.FindingsSink) Error!void {
    const maxval: u32 = if (preset.MAXVAL != 0) preset.MAXVAL else (@as(u32, 1) << @intCast(P)) - 1;
    var buf: [128]u8 = undefined;
    for (0..scan.num_components) |i| {
        const tmi = scan.tmi[i];
        if (tmi == 0) continue;
        if (scan.pt != 0) if (sink) |s| {
            const detail = std.fmt.bufPrint(&buf, "Tmi {d} with point transform Pt {d}; all Tmi shall be 0 (T.87 C.2.3)", .{ tmi, scan.pt }) catch buf[0..0];
            s.emitExact(.warn, .jpegls_mapping_with_point_transform, @intCast(scan.tmi_at[i]), detail) catch return error.OutOfMemory;
        };
        const table = tables[tmi] orelse {
            if (sink) |s| {
                const detail = std.fmt.bufPrint(&buf, "TID {d} for scan component {d} is not specified (T.87 C.2.3)", .{ tmi, i }) catch buf[0..0];
                s.emitExact(.fail, .jpegls_mapping_table_undefined, @intCast(scan.tmi_at[i]), detail) catch return error.OutOfMemory;
            }
            return error.BackendError;
        };
        const entries = table.bytes.items.len / table.wt;
        if (entries != maxval + 1) {
            if (sink) |s| {
                const detail = std.fmt.bufPrint(&buf, "entries: TID {d} has {d} entries, not MAXVAL + 1 = {d}, at the scan at offset {d} (T.87 C.2.4.1.2)", .{ tmi, entries, maxval + 1, scan.tmi_at[i] }) catch buf[0..0];
                s.emitExact(.fail, .jpegls_mapping_table_invalid, @intCast(table.lse_at), detail) catch return error.OutOfMemory;
            }
            return error.BackendError;
        }
    }
}

/// T.87 clause 7: map each decoded sample through its component's table.
/// T.87 defines no interpretation for entries wider than one byte, so
/// those return NotImplemented here; validation never maps.
pub fn applyMapping(image: *types.Image, scan: *const ScanInfo, tables: *const [256]?MappingTable) Error!void {
    if (!scan.mapping_table) return;
    const channels: usize = image.channels;
    const wide = image.bits_per_sample > 8;
    for (0..channels) |ch| {
        const tmi = channelTmi(scan, channels, ch);
        if (tmi == 0) continue;
        const table = tables[tmi].?;
        if (table.wt != 1) return error.NotImplemented;
        var i = ch;
        while (i < @as(usize, image.width) * image.height * channels) : (i += channels) {
            if (wide) {
                const rx = std.mem.readInt(u16, image.pixels[2 * i ..][0..2], native_endian);
                std.mem.writeInt(u16, image.pixels[2 * i ..][0..2], table.bytes.items[rx], native_endian);
            } else {
                const rx: usize = image.pixels[i];
                image.pixels[i] = table.bytes.items[rx];
            }
        }
    }
}

