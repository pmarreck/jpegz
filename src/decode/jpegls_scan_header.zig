//! JPEG-LS scan header faults (T.87 C.2.3 and A.2; validate, 2026-11-29).
//!
//! T.87 fixes the header's size (Ls = 6 + 2*Ns) and ILV 0 fixes Ns = 1, so
//! the fields check each other. A fault names the field the others
//! contradict, and claims an exact offset only when they do. Checked in
//! validate's order, so a bad length is named before any entropy data is
//! read:
//!   1. Ns of 0, above 4 or above Nf: sos_component_mismatch at Ns, exact.
//!   2. Ls != 6 + 2*Ns: when Ls names a valid Ns (even, (Ls - 6) / 2 in
//!      1..min(4, Nf), and 1 under ILV 0), the fields agree on the Ns this
//!      byte should hold: sos_component_mismatch at Ns, exact. Otherwise no
//!      Ns fits Ls: bad_marker_length at Ls, exact.
//!   3. A component selector repeated within the scan, undeclared by the
//!      SOF, or already coded by an earlier ILV 0 scan:
//!      sos_component_mismatch at that Cs (exact, but an undeclared Cs keeps
//!      the walk's shared check's inexact form).
//!   4. ILV 0 with Ns != 1 in a header that agrees with itself:
//!      sos_component_mismatch at the ILV byte, not exact (one changed ILV
//!      byte explains it, but a writer could also have set it wrong).
//! The marker walk and the tolerant decoder both call `diagnose`, so a
//! skipped scan carries the same finding either way.

const std = @import("std");
const scan_fault = @import("scan_fault.zig");

pub const Fault = scan_fault.Fault;

pub const text = struct {
    pub const ns_invalid = "JPEG-LS SOS Ns must be 1..4 and cannot exceed SOF Nf (T.87 C.2.3)";
};

/// What is known of the frame when a scan starts.
pub const Frame = struct {
    /// Nf, the frame's component count.
    nf: usize,
    /// Component IDs the SOF declares.
    declared: *const [256]bool,
    /// Components coded by earlier ILV 0 scans of the frame.
    coded: *const [256]bool,
};

/// A fault whose detail is formatted into its own buffer.
fn faultf(code: anytype, offset: usize, exact: bool, comptime fmt: []const u8, args: anytype) Fault {
    var f = Fault{ .code = code, .offset = offset, .exact = exact };
    f.len = if (std.fmt.bufPrint(&f.buf, fmt, args)) |msg| msg.len else |_| 0;
    return f;
}

fn readU16(data: []const u8, at: usize) usize {
    return (@as(usize, data[at]) << 8) | data[at + 1];
}

/// The Ns that a length `ls` implies, if it is valid for the frame: Ls =
/// 6 + 2*Ns with Ns in 1..min(4, Nf), and Ns = 1 when the ILV byte at the
/// position that length gives (the segment's second-to-last byte) is 0.
fn nsFromLength(data: []const u8, pos: usize, ls: usize, nf: usize) ?usize {
    if (ls < 8 or (ls - 6) % 2 != 0) return null;
    const n = (ls - 6) / 2;
    if (n > @min(4, nf)) return null;
    if (data[pos + ls - 2] == 0 and n != 1) return null;
    return n;
}

/// The first fault in the JPEG-LS SOS whose length field is at `pos`, in
/// the order above. Null when the header agrees with itself and names
/// declared, uncoded components, or when the segment runs past the data
/// (truncation, which the walk reports, not a header fault). With
/// `undeclared` false, undeclared selectors are left to the caller: the
/// walk's shared selector check reports each one.
pub fn diagnose(data: []const u8, pos: usize, frame: Frame, undeclared: bool) ?Fault {
    if (pos + 3 > data.len) return null;
    const ls = readU16(data, pos);
    if (ls < 2 or pos + ls > data.len) return null;
    const body = pos + 2;
    const ns: usize = data[body];
    if (ns == 0 or ns > 4 or ns > frame.nf) return Fault.of(.sos_component_mismatch, body, true, text.ns_invalid);
    if (ls != 6 + 2 * ns) {
        if (nsFromLength(data, pos, ls, frame.nf)) |n|
            return faultf(.sos_component_mismatch, body, true, "JPEG-LS SOS Ns={d}, but its length {d} fits Ns={d} (T.87 C.2.3: Ls = 6 + 2*Ns)", .{ ns, ls, n });
        return faultf(.bad_marker_length, pos, true, "JPEG-LS SOS length {d} fits no valid Ns (T.87 C.2.3: Ls = 6 + 2*Ns)", .{ls});
    }
    var seen = [_]bool{false} ** 256;
    for (0..ns) |j| {
        const at = body + 1 + 2 * j;
        const cs = data[at];
        if (seen[cs]) return Fault.of(.sos_component_mismatch, at, true, scan_fault.text.cs_repeated);
        seen[cs] = true;
        if (!frame.declared[cs]) {
            if (undeclared) return Fault.of(.sos_component_mismatch, at, false, scan_fault.text.cs_undeclared);
            continue;
        }
        if (frame.coded[cs])
            return faultf(.sos_component_mismatch, at, true, "JPEG-LS SOS names component {d}, already coded by an earlier ILV 0 scan (T.87 A.2)", .{cs});
    }
    const ilv_at = body + 1 + 2 * ns + 1;
    if (data[ilv_at] == 0 and ns != 1)
        return faultf(.sos_component_mismatch, ilv_at, false, "JPEG-LS SOS has ILV 0 with Ns={d}; ILV 0 codes one component per scan (T.87 A.2)", .{ns});
    return null;
}

/// The component an ILV 0 scan codes, when its header agrees with itself
/// (Ns = 1, Ls = 8, ILV 0); null for any other scan.
pub fn ilv0Component(data: []const u8, pos: usize) ?u8 {
    if (pos + 8 > data.len or readU16(data, pos) != 8 or data[pos + 2] != 1) return null;
    if (data[pos + 6] != 0) return null;
    return data[pos + 3];
}

/// The end of a skipped scan: the next marker that is not RSTm, searched
/// from just after the length field, since a contradicted length cannot
/// be trusted to find the entropy data. Null when no marker follows.
pub fn skipScan(data: []const u8, pos: usize) ?usize {
    return @import("jpegls_markers.zig").endOfScan(data, pos + 2);
}

test "the Ns, Ls and ILV rows name the field the others contradict" {
    const declared = blk: {
        var d = [_]bool{false} ** 256;
        for ([_]u8{ 1, 2, 3 }) |id| d[id] = true;
        break :blk d;
    };
    const none = [_]bool{false} ** 256;
    const frame: Frame = .{ .nf = 3, .declared = &declared, .coded = &none };
    // FF DA, then Ls, Ns, (Cs, Tm)*, NEAR, ILV, Pt. The length field is at 2.
    const good = [_]u8{ 0xFF, 0xDA, 0, 8, 1, 2, 0, 0, 0, 0 };
    try std.testing.expect(diagnose(&good, 2, frame, true) == null);
    try std.testing.expectEqual(@as(?u8, 2), ilv0Component(&good, 2));
    // Ns 1 -> 2 with Ls 8, ILV 0: Ls fits Ns = 1, so Ns is named, exactly.
    var ns2 = good;
    ns2[4] = 2;
    const f1 = diagnose(&ns2, 2, frame, true).?;
    try std.testing.expectEqual(@as(usize, 4), f1.offset);
    try std.testing.expect(f1.exact and f1.code == .sos_component_mismatch);
    // Ls 8 -> 9: no Ns fits, so Ls is named.
    const ls9 = [_]u8{ 0xFF, 0xDA, 0, 9, 1, 2, 0, 0, 0, 0, 0 };
    const f2 = diagnose(&ls9, 2, frame, true).?;
    try std.testing.expectEqual(@as(usize, 2), f2.offset);
    try std.testing.expect(f2.code == .bad_marker_length);
    // ILV 0 with Ns = 2 in a header that agrees with itself: the ILV byte,
    // not exact.
    const ilv = [_]u8{ 0xFF, 0xDA, 0, 10, 2, 2, 0, 3, 0, 0, 0, 0 };
    const f3 = diagnose(&ilv, 2, frame, true).?;
    try std.testing.expectEqual(@as(usize, 10), f3.offset);
    try std.testing.expect(!f3.exact);
    // A repeat within the scan comes before the ILV row.
    const rep = [_]u8{ 0xFF, 0xDA, 0, 10, 2, 2, 0, 2, 0, 0, 0, 0 };
    try std.testing.expectEqual(@as(usize, 7), diagnose(&rep, 2, frame, true).?.offset);
}
