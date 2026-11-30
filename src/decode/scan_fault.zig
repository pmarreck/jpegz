//! Scan-header faults shared by the marker walk (validator_sos.zig) and the
//! decoders' tolerant mode. When a lenient decode cannot use a scan's
//! header, it names the fault exactly as the validator does (same code,
//! offset and text), skips the scan and keeps decoding (owner, 2026-11-28).

const std = @import("std");
const FindingCode = @import("../core/errors.zig").FindingCode;
const FindingsSink = @import("findings.zig").FindingsSink;
const isKIdOneFrame = @import("baseline_markers.zig").isKIdOneFrame;
const isKIdOneScan = @import("baseline_markers.zig").isKIdOneScan;

/// Detail texts, one source for both the walker and the decoders.
pub const text = struct {
    pub const ns_invalid = "SOS Ns must be 1..4 and cannot exceed SOF Nf";
    pub const length_invalid = "SOS length must equal 6 + 2*Ns (T.81 B.2.3)";
    pub const seq_ns_invalid = "sequential SOS Ns must be 1..4 and cannot exceed SOF Nf";
    pub const seq_length_invalid = "sequential SOS length must equal 6 + 2*Ns";
    pub const cs_repeated = "SOS repeats a component selector Cs";
    pub const cs_undeclared = "SOS component selector Cs not declared in SOF";
    pub const spectral_invalid = "progressive SOS spectral/approximation parameters violate T.81 §G";
    pub const table_missing = "scan names a Huffman table that no DHT segment defines";
};

/// Finding 75's detail for component `cs` whose Td or Ta (or both) is
/// judged bad (above 3; lossless Ta is not judged).
pub fn selectorDetail(buf: []u8, cs: u8, td: u8, ta: u8, td_bad: bool, ta_bad: bool) []const u8 {
    return (if (td_bad and ta_bad)
        std.fmt.bufPrint(buf, "SOS component {d}: td={d} and ta={d} name no table destination (T.81 Table B.3: 0..3)", .{ cs, td, ta })
    else
        std.fmt.bufPrint(buf, "SOS component {d}: {s}={d} names no table destination (T.81 Table B.3: 0..3)", .{ cs, if (td_bad) "td" else "ta", if (td_bad) td else ta })) catch "SOS Td/Ta outside T.81 Table B.3";
}

/// Finding detail for a nonzero Ta in a lossless scan (T.81 Table B.3
/// gives 0), with a Td past 3 named too when `td_bad`.
pub fn losslessTaDetail(buf: []u8, cs: u8, td: u8, ta: u8, td_bad: bool) []const u8 {
    return (if (td_bad)
        std.fmt.bufPrint(buf, "SOS component {d}: td={d} names no table destination (T.81 Table B.3: 0..3), and ta={d} in a lossless scan (B.3: 0)", .{ cs, td, ta })
    else
        std.fmt.bufPrint(buf, "SOS component {d}: ta={d} in a lossless scan (T.81 Table B.3: 0)", .{ cs, ta })) catch "SOS Ta in a lossless scan is not 0 (T.81 Table B.3)";
}

/// Finding detail for an AC scan coding more than one component.
pub fn acNsDetail(buf: []u8, ss: u8, ns: u8) []const u8 {
    return std.fmt.bufPrint(buf, "AC scan (Ss={d}) has Ns={d}; AC scans code one component (T.81 G.1.1.1.1)", .{ ss, ns }) catch "AC scans code one component (T.81 G.1.1.1.1)";
}

/// Finding detail for a refinement scan whose Al is not Ah - 1.
pub fn refineDetail(buf: []u8, ah: u8, al: u8) []const u8 {
    return std.fmt.bufPrint(buf, "refinement scan has Ah={d} and Al={d}; Al must be Ah - 1 (T.81 G.1.1.1.1)", .{ ah, al }) catch "refinement scan Al must be Ah - 1 (T.81 G.1.1.1.1)";
}

/// Record `fault` in `sink`, exact or not as the walker records it.
pub fn emit(sink: ?*FindingsSink, fault: *const Fault) !void {
    const s = sink orelse return;
    if (fault.exact) try s.emitExact(.fail, fault.code, fault.offset, fault.detail()) else try s.emit(.fail, fault.code, fault.offset, fault.detail());
}

/// One scan-header fault, as the walker would report it first.
pub const Fault = struct {
    code: FindingCode,
    offset: usize,
    exact: bool,
    buf: [112]u8 = undefined,
    len: usize = 0,

    pub fn detail(self: *const Fault) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn of(code: FindingCode, offset: usize, exact: bool, msg: []const u8) Fault {
        var f = Fault{ .code = code, .offset = offset, .exact = exact };
        const n = @min(msg.len, f.buf.len);
        @memcpy(f.buf[0..n], msg[0..n]);
        f.len = n;
        return f;
    }
};

pub const Kind = enum { progressive, sequential };

/// The first fault the marker walk reports for the SOS whose length field
/// is at `pos`, among those that stop a decoder: Ns, length, Td/Ta,
/// component selectors and (progressive) the spectral parameters. Null
/// when the header is complete and none applies, or the segment runs past
/// the data (truncation, not a header fault).
pub fn diagnose(data: []const u8, pos: usize, frame: anytype, kind: Kind) ?Fault {
    if (pos + 2 > data.len) return null;
    const seg_len = (@as(usize, data[pos]) << 8) | data[pos + 1];
    if (pos + seg_len > data.len) return null;
    const body = pos + 2;
    const nf: usize = frame.num_components;
    const ns: usize = if (seg_len > 2) data[body] else 0;
    const ns_bad = seg_len <= 2 or ns == 0 or ns > 4 or ns > nf;
    const length_bad = seg_len < 6 or seg_len != 6 + 2 * ns;
    if (kind == .progressive) {
        if (ns_bad) return Fault.of(.sos_component_mismatch, body, true, text.ns_invalid);
        if (length_bad) return Fault.of(.bad_marker_length, pos, true, text.length_invalid);
    }
    // Finding 75, with a complete selector list.
    if (!ns_bad and !length_bad) for (0..ns) |j| {
        const at = body + 2 + 2 * j;
        const td = data[at] >> 4;
        const ta = data[at] & 0x0F;
        if (td > 3 or ta > 3) {
            var f = Fault{ .code = .sos_table_selector_invalid, .offset = at, .exact = true };
            f.len = selectorDetail(&f.buf, data[at - 1], td, ta, td > 3, ta > 3).len;
            return f;
        }
    };
    if (kind == .sequential) {
        if (seg_len < 6) return Fault.of(.bad_marker_length, pos, true, text.seq_length_invalid);
        if (ns_bad) return Fault.of(.sos_component_mismatch, body, true, text.seq_ns_invalid);
        if (length_bad) return Fault.of(.bad_marker_length, pos, true, text.seq_length_invalid);
    }
    // Component selectors: a repeat (complete list only), then an
    // undeclared selector. Finding 70's frame resolves its scan by position.
    const by_position = isKIdOneFrame(frame) and isKIdOneScan(data[body .. pos + seg_len]);
    var seen = [_]bool{false} ** 256;
    for (0..ns) |j| {
        const at = body + 1 + 2 * j;
        const cs = data[at];
        if (!by_position and seen[cs]) return Fault.of(.sos_component_mismatch, at, true, text.cs_repeated);
        seen[cs] = true;
        const declared = for (frame.components[0..nf]) |c| {
            if (c.id == cs) break true;
        } else false;
        if (!declared) return Fault.of(.sos_component_mismatch, at, false, text.cs_undeclared);
    }
    if (kind == .progressive) {
        const spec = body + 1 + 2 * ns;
        const ss = data[spec];
        const se = data[spec + 1];
        const ah = data[spec + 2] >> 4;
        const al = data[spec + 2] & 0x0F;
        if (ss > 63 or se > 63 or ah > 13 or al > 13 or (ss == 0 and se != 0) or (ss != 0 and se < ss))
            return Fault.of(.progressive_scan_invalid, spec, false, text.spectral_invalid);
        if (ah != 0 and al + 1 != ah) {
            var f = Fault{ .code = .progressive_scan_invalid, .offset = spec + 2, .exact = true };
            f.len = refineDetail(&f.buf, ah, al).len;
            return f;
        }
        if (ss != 0 and ns != 1) {
            var f = Fault{ .code = .progressive_scan_invalid, .offset = body, .exact = true };
            f.len = acNsDetail(&f.buf, ss, @intCast(ns)).len;
            return f;
        }
    }
    return null;
}
