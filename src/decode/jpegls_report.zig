//! JPEG-LS (T.87) scan reporting: the entropy faults a scan decoder can hit
//! and the findings they become, and the per-scan report of where a fault
//! points and whether reads ran past the entropy data.

const std = @import("std");
const errors = @import("../core/errors.zig");
const bitstream = @import("jpegls_bitstream");
const findings_mod = @import("findings.zig");
const Error = errors.DecodeError;

/// Entropy faults a scan decoder can hit. Each becomes a FAIL finding
/// (validate rulings 2026-11-21) via the exhaustive `faultFinding`. A
/// strict decode then returns `BackendError`; a tolerant one abandons the
/// rest of the restart interval and goes on (`Tolerance`).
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
    /// Tolerant decoding (owner, 2026-11-28): faults are recorded where
    /// they happen and the scan goes on (see `Tolerance`).
    lenient: bool = false,
    /// A tolerant decode already reported the reads past the entropy data,
    /// with the fault they caused.
    starvation_reported: bool = false,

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

    /// Tolerant decoding: report `fault` now, as `decodeScanReported` reports
    /// the fault that stops a strict decode: as the reads past the entropy
    /// data it came from, when the current interval's reads ran out, or as
    /// its own finding at the offset it points to.
    pub fn record(self: *ScanReport, br: *const bitstream.BitReader, fault: ScanFault) Error!void {
        self.capture(br);
        const s = self.sink orelse return;
        if (br.segment_starved) {
            if (self.starvation_reported) return;
            self.starvation_reported = true;
            return self.starvation(s, self.base + br.data.len);
        }
        const finding = faultFinding(fault);
        s.emitExact(.fail, finding.code, @intCast(self.base + self.fault_at), finding.detail) catch return error.OutOfMemory;
    }

    /// Report reads that ran past the entropy data: at the end of the input
    /// (`truncated_stream`), or at a marker (`insufficient_data`, or 57 for an
    /// RSTm inside an interval), with the parity validate asked for.
    /// `data_len` is the input's length.
    pub fn starvation(self: *const ScanReport, s: *findings_mod.FindingsSink, data_len: usize) Error!void {
        if (self.exhausted) {
            // data_len is not a byte of the input, so this offset is not exact.
            s.emit(.fail, .truncated_stream, @intCast(data_len), "JPEG-LS entropy data ended before every line was decoded") catch return error.OutOfMemory;
        } else if (self.marker_at) |at| {
            const rst = self.marker_byte >= 0xD0 and self.marker_byte <= 0xD7;
            s.emitExact(.fail, if (rst) .restart_marker_unexpected else .insufficient_data, @intCast(self.base + at),
                if (rst) "RSTm inside a restart interval: entropy data ended early" else "marker reached before every line was decoded") catch return error.OutOfMemory;
        }
    }
};

/// Tolerant decoding of one scan (owner, 2026-11-28: keep going). After a
/// fault's finding is recorded, the rest of its restart interval (or of the
/// scan, without restarts) is abandoned: each of its samples is predicted
/// from its neighbors by the MED predictor alone (T.87 A.4.1), with no
/// context correction, since the contexts after a fault are unknown.
/// Decoding resumes just past the next RSTm (`jpegls_scan.restartBoundary`).
/// A strict decode never abandons: every fault propagates.
pub const Tolerance = struct {
    lenient: bool,
    abandoned: bool = false,
    /// No RSTm followed an abandoned interval: the scan's data has ended,
    /// so its remaining intervals are abandoned too, without findings.
    ended: bool = false,

    /// After a scan error: true when tolerant decoding recorded the fault
    /// and abandoned the interval; false when the error propagates.
    pub fn fault(self: *Tolerance, report: *ScanReport, br: *const bitstream.BitReader, err: ScanError) Error!bool {
        if (!self.lenient) return false;
        const f = asFault(err) orelse return false;
        try report.record(br, f);
        self.abandoned = true;
        return true;
    }
};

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
