//! Honest JPEG 2000 and JPEG XL validation result translation.
//!
//! The facade preserves each leaf's raw finding code and validation outcome.
//! Unknown future leaf codes fail closed as indeterminate instead of being
//! silently promoted to valid or mislabeled as corrupt.

const std = @import("std");
const jp2z = @import("jp2z");
const libjxlz = @import("libjxlz");
const errors = @import("core/errors.zig");
const build_options = @import("jpegz_build_options");

// The JPEG XL half lives in facade_jxl_map.zig (code mapping) and
// facade_jxl.zig (running libjxlz); its public names are re-exported here.
pub const JxlOrigin = @import("facade_jxl_map.zig").JxlOrigin;
pub const mapJxlFindingWithOrigin = @import("facade_jxl_map.zig").mapJxlFindingWithOrigin;
pub const mapJxlFinding = @import("facade_jxl_map.zig").mapJxlFinding;
pub const validateJxl = @import("facade_jxl.zig").validateJxl;

// Their tests run only when the files are referenced from a test.
test {
    _ = @import("facade_jxl_map.zig");
    _ = @import("facade_jxl.zig");
    _ = @import("facade_jxl_depth.zig");
}

/// Whether this build linked the JPEG XL validator. False only where Brotli is
/// unavailable for the target (currently mingw-w64); see `-Dwith-jxl` in
/// build.zig for why, and what it would take to remove the option.
pub const with_jxl = build_options.with_jxl;

pub const Severity = errors.Severity;
pub const FindingCode = errors.FindingCode;

pub const StrictVerdict = enum(u8) {
    valid,
    corrupt,
    unsupported,
    indeterminate,
    /// Recognized encoder defect, distinct from ordinary warning treatment.
    /// Appended wire value: existing verdicts retain their numbers.
    known_defect = 4,
};

pub const ValidatorSource = enum(u8) {
    jp2z,
    libjxlz,
    /// jpegz's own cleanroom T.81 / T.87 validator. Appended 2026-08-06 when
    /// `validateAny` began routing the JPEG leg through this same result type.
    jpegz,
};

pub const ValidationFormat = enum(u8) {
    jpeg2000,
    jpeg_xl,
    /// T.81 and T.87 both open with SOI and are validated by the same walker,
    /// so they share one format here; `ValidationReport.variant` is what
    /// separates baseline from progressive from JPEG-LS.
    jpeg,
    /// No JPEG-family signature matched. Distinct from every verdict: this
    /// says which validator ran (none), not whether the bytes are damaged.
    unknown,
};

/// The 12-byte JP2 signature box (T.800 §I.5.1) and its JPEG XL counterpart
/// (18181-2 §3.1). They are byte-identical except for the 4-byte type field,
/// which is the only thing that may be used to tell them apart.
const jp2_signature_box = [_]u8{
    0x00, 0x00, 0x00, 0x0C, 'j', 'P', ' ', ' ', 0x0D, 0x0A, 0x87, 0x0A,
};
const jxl_signature_box = [_]u8{
    0x00, 0x00, 0x00, 0x0C, 'J', 'X', 'L', ' ', 0x0D, 0x0A, 0x87, 0x0A,
};

/// Classify a byte string into the JPEG-family container that owns it, using
/// magic numbers only — no parsing, no allocation, no I/O.
///
/// This is the routing decision `validateAny` makes, split out so it can be
/// tested as a classifier over a labeled corpus (both sensitivity and
/// specificity) rather than as a predicate over one happy example. Answering
/// `.unknown` is a real answer: it keeps foreign bytes from being handed to a
/// validator that would then describe them in a vocabulary they never claimed.
pub fn sniff(data: []const u8) ValidationFormat {
    if (data.len >= jp2_signature_box.len) {
        const head = data[0..jp2_signature_box.len];
        if (std.mem.eql(u8, head, &jp2_signature_box)) return .jpeg2000;
        if (std.mem.eql(u8, head, &jxl_signature_box)) return .jpeg_xl;
    }
    if (data.len >= 2 and data[0] == 0xFF) return switch (data[1]) {
        0xD8 => .jpeg, // SOI — T.81 §B.1.1.3, shared by T.87
        0x4F => .jpeg2000, // SOC — T.800 §A.4.1
        0x0A => .jpeg_xl, // bare codestream — 18181-1 §9.1
        else => .unknown,
    };
    return .unknown;
}

/// Secondary JPEG identity for input whose first two bytes are not an intact
/// SOI and carry no other signature: the number of complete T.81/T.87 marker
/// segments chained from offset 2, where an intact SOI would hand off, when
/// there are at least `damaged_soi_min_segments`; otherwise null. Validate
/// asked (2026-11-05) that such a stream keep its identity, so damaged SOI
/// bytes report corruption rather than an unrecognized container.
pub fn damagedSoiSegments(data: []const u8) ?usize {
	if (sniff(data) != .unknown) return null;
	var pos: usize = 2;
	var count: usize = 0;
	while (pos + 4 <= data.len and data[pos] == 0xFF and isSegmentMarker(data[pos + 1])) {
		const length = (@as(usize, data[pos + 2]) << 8) | data[pos + 3];
		if (length < 2 or length > data.len - pos - 2) break;
		count += 1;
		// Entropy-coded data follows a scan header; the chain ends there.
		if (data[pos + 1] == 0xDA) break;
		pos += 2 + length;
	}
	return if (count >= damaged_soi_min_segments) count else null;
}

pub const damaged_soi_min_segments = 2;

/// Length-prefixed markers T.81 (B.1.1.4, Annex J) and T.87 assign before or
/// at the first scan: SOFn, DHT, DAC, SOS, DQT, DNL, DRI, DHP, EXP, APPn,
/// SOF55, LSE and COM. Reserved and standalone markers do not count.
fn isSegmentMarker(code: u8) bool {
	return switch (code) {
		0xC0...0xCF, 0xDA...0xDF, 0xE0...0xEF, 0xF7, 0xF8, 0xFE => true,
		else => false,
	};
}

pub const StrictFinding = struct {
    source: ValidatorSource,
    leaf_code: u32,
    code: ?FindingCode,
    severity: Severity,
    /// False when the leaf identified a terminal condition but has not yet
    /// audited whether that condition is a recoverable warning or hard error.
    is_assessed: bool = true,
    offset: ?u64 = null,
    host_offset: ?u64 = null,
    offset_is_exact: bool = false,
    detail: ?[]const u8 = null,
};

pub const StrictValidationResult = struct {
    verdict: StrictVerdict,
    format: ValidationFormat,
    /// Which storage variant was detected inside `format`. `format` is the
    /// routing answer (which validator ran); this is the codec detail beneath
    /// it — baseline vs progressive vs arithmetic vs JPEG-LS all sniff as
    /// `.jpeg`, and collapsing them would make the report less specific than
    /// the severity-rated one it replaces.
    variant: errors.Variant = .unknown,
    width: ?u32 = null,
    height: ?u32 = null,
    frames_validated: u32 = 0,
    /// Leaf-reported decode state. Null means that leaf version did not expose
    /// the field, rather than guessing completion from its aggregate verdict.
    decode_complete: ?bool = null,
    /// How far the leaf's validation got. Null when the leaf does not report
    /// it, or when its report contradicts itself (facade_jxl_depth.zig).
    depth: ?ValidationDepth = null,
    reported_finding_count: ?u64 = null,
    reported_warning_count: ?u64 = null,
    /// INFO-origin findings the leaf reported (libjxlz's observation_count),
    /// null when the leaf does not count them.
    reported_observation_count: ?u64 = null,
    findings: std.ArrayList(StrictFinding) = .empty,

    pub fn isValid(self: StrictValidationResult) bool {
        return self.verdict == .valid;
    }

    pub fn deinit(self: *StrictValidationResult, allocator: std.mem.Allocator) void {
        for (self.findings.items) |finding| {
            if (finding.detail) |detail| allocator.free(detail);
        }
        self.findings.deinit(allocator);
        self.* = undefined;
    }
};

pub const MappedFinding = struct {
    verdict: StrictVerdict,
    code: ?FindingCode,
    severity: Severity,
};

fn mappedJp2Code(raw: u32, container_ok: bool) ?FindingCode {
	if (std.enums.fromInt(jp2z.FindingCode, raw) == null) return null;
    if (raw == @intFromEnum(jp2z.FindingCode.missing_soi)) {
        return if (container_ok) .jp2_invalid_codestream else .jp2_invalid_signature;
    }
    return std.enums.fromInt(FindingCode, raw);
}

/// Maps one jp2z finding without discarding its unsupported or unknown state.
/// The caller separately retains `raw` as `StrictFinding.leaf_code`.
pub fn mapJp2Finding(raw: u32, severity: Severity, container_ok: bool) MappedFinding {
    const code = mappedJp2Code(raw, container_ok);
    if (code == null) return .{ .verdict = .indeterminate, .code = null, .severity = .warn };
    if (raw == @intFromEnum(jp2z.FindingCode.jp2_unsupported_marker_ignored)) {
        return .{ .verdict = .unsupported, .code = code, .severity = severity };
    }
	// Finding 261 proves invalid termination even with lenient WARN treatment.
    return .{
		.verdict = if (severity == .fail or code == .cblk_contribution_ends_ff) .corrupt else .valid,
        .code = code,
        .severity = severity,
    };
}

/// Runs jp2z's public strict pure-Zig validator and translates its full report.
pub fn validateJp2(
    allocator: std.mem.Allocator,
    data: []const u8,
    container_ok: bool,
) error{OutOfMemory}!StrictValidationResult {
    var leaf = try jp2z.deepValidate(allocator, data, true);
    defer leaf.deinit(allocator);

    var result = StrictValidationResult{
        .verdict = .valid,
        .format = .jpeg2000,
        .variant = .jpeg2000,
        .width = leaf.width,
        .height = leaf.height,
    };
    errdefer result.deinit(allocator);
    try result.findings.ensureTotalCapacity(allocator, leaf.findings.items.len);

    var saw_unknown = false;
    var saw_unsupported = false;
    var saw_corrupt = false;
    for (leaf.findings.items) |finding| {
        const severity: Severity = @enumFromInt(@intFromEnum(finding.severity));
        const mapped = mapJp2Finding(@intFromEnum(finding.code), severity, container_ok);
        saw_unknown = saw_unknown or mapped.code == null;
        saw_unsupported = saw_unsupported or mapped.verdict == .unsupported;
        saw_corrupt = saw_corrupt or mapped.verdict == .corrupt;
		// Some leaf truncation positions describe a declared end beyond the
		// supplied buffer. Preserve that evidence without inventing a byte.
		const offset: ?u64 = if (finding.offset) |value|
			(if (value <= data.len) value else null)
		else
			null;
		const detail = if (finding.offset != null and offset == null)
			try std.fmt.allocPrint(allocator, "{s}{s}Leaf reported position {d} beyond input length {d}.",
				.{ finding.detail orelse "", if (finding.detail != null) " " else "", finding.offset.?, data.len })
		else if (finding.detail) |value|
			try allocator.dupe(u8, value)
		else
			null;
        result.findings.appendAssumeCapacity(.{
            .source = .jp2z,
            .leaf_code = @intFromEnum(finding.code),
            .code = mapped.code,
            .severity = mapped.severity,
            .offset = offset,
			.host_offset = offset,
            .detail = detail,
        });
    }
    result.verdict = if (saw_corrupt)
        .corrupt
    else if (saw_unknown or leaf.overall == .fail)
        .indeterminate
    else if (saw_unsupported)
        .unsupported
    else
        .valid;
    return result;
}

// The alias itself has to branch: naming `libjxlz.validation.Options` in a
// signature forces analysis of libjxlz, which is what reaches Brotli. The
// stand-in keeps the call shape identical so consumers compile either way.
/// How far a leaf's validation got (libjxlz's achieved-depth report).
pub const DepthTier = enum {
    /// Stopped before the headers: invalid argument, input limit, invalid
    /// signature, missing or corrupt headers.
    none,
    /// Headers and container parsed, but not every frame decoded or bounded.
    headers,
    /// Stopped before the last frame decoded, but every remaining frame's
    /// header, TOC and extent was checked without decoding pixel data.
    bounds,
    /// Every frame decoded: exactly when `decode_complete`.
    decoded,
};

/// libjxlz's enum of parts a file contains that it carries without
/// checking, re-exported so consumers switch on it exhaustively: a part
/// added at a libjxlz repin then fails their compile. The disabled build
/// reports no depth.
pub const JxlUncheckedPart = if (with_jxl)
    libjxlz.ffi.decode.JxlValidationUnchecked
else
    enum(u6) { JXL_VALIDATION_UNCHECKED_NONE = 0 };

pub const ValidationDepth = struct {
    tier: DepthTier,
    /// Parts present but not checked. From `headers` up the container was
    /// parsed completely, so a part not listed is absent from the file; at
    /// `none` an absent part proves nothing.
    unchecked: std.EnumSet(JxlUncheckedPart),
};

pub const JxlOptions = if (with_jxl) libjxlz.validation.Options else struct {
    host_byte_offset: u64 = 0,
    // Callers set these even when the validator is compiled out. The disabled
    // path ignores them and reports that the validator is unavailable.
    max_pixels: u64 = 268_435_456,
    max_decoded_samples: u64 = 1_073_741_824,
};
pub const default_jxl_options: JxlOptions =
    if (with_jxl) libjxlz.validation.default_options else .{};

/// libjxlz's own finding enum, re-exported so consumers can switch on a JXL
/// leaf code exhaustively: a code added by a libjxlz repin then fails their
/// compile instead of falling into an `else`. The disabled build has no leaf.
pub const JxlLeafFindingCode = if (with_jxl)
	libjxlz.ffi.decode.JxlValidationFindingCode
else
	enum(c_int) { JXL_VALIDATION_FINDING_NONE = 0 };

/// The typed libjxlz code behind a finding. Null for findings from another
/// source and for a raw code outside the pinned enum; `leaf_code` keeps the
/// raw number in both cases.
pub fn jxlLeafCode(finding: StrictFinding) ?JxlLeafFindingCode {
	if (finding.source != .libjxlz) return null;
	return std.enums.fromInt(JxlLeafFindingCode, @as(i32, @bitCast(finding.leaf_code)));
}
