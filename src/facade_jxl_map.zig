//! libjxlz finding codes and origins mapped to jpegz verdicts, codes and
//! severities (split from facade_validation.zig).

const std = @import("std");
const libjxlz = @import("libjxlz");
const with_jxl = @import("facade_validation.zig").with_jxl;
const FindingCode = @import("facade_validation.zig").FindingCode;
const MappedFinding = @import("facade_validation.zig").MappedFinding;

pub fn jxlCode(raw: i32) ?FindingCode {
    return switch (raw) {
        1 => .jxl_invalid_signature,
        2 => .jxl_truncated,
        3 => .jxl_malformed,
        4 => .jxl_unsupported_feature,
        5 => .jxl_resource_limit,
        6 => .jxl_out_of_memory,
        7 => .jxl_invalid_argument,
        8 => .jxl_unclassified_decoder_error,
        9 => .jxl_nonzero_padding,
        10 => .jxl_invalid_context_map,
        11 => .jxl_invalid_ma_tree,
        12 => .jxl_invalid_ans_state,
        13 => .jxl_truncated_box_header,
        14 => .jxl_invalid_ac_nonzero_count,
        15 => .jxl_invalid_hybrid_uint_config,
        16 => .jxl_invalid_histogram,
		17 => .jxl_invalid_icc_symbol,
		18 => .jxl_invalid_modular_transform,
		19 => .jxl_trailing_data,
		20 => .jxl_invalid_coefficient_order,
		21 => .jxl_invalid_patch,
		22 => .jxl_invalid_ac_strategy,
		23 => .jxl_invalid_toc_permutation,
        else => null,
    };
}

/// libjxlz's per-finding origin (validate TERMINOLOGY A2-A4), mirrored so a
/// build without JPEG XL still compiles. The test below fails to compile when
/// libjxlz appends an origin this mapping does not classify. (A top-level
/// check would analyze libjxlz's exported C API in every consumer.)
pub const JxlOrigin = enum(i32) { none = 0, fail = 1, warn = 2, info = 3, known_defect = 4 };

test "JxlOrigin mirrors libjxlz's origin enum exactly" {
	comptime if (with_jxl) {
		const leaf_fields = @typeInfo(libjxlz.ffi.decode.JxlValidationOrigin).@"enum".fields;
		if (leaf_fields.len != @typeInfo(JxlOrigin).@"enum".fields.len)
			@compileError("libjxlz changed JxlValidationOrigin; classify the new origin in mapJxlFindingWithOrigin");
		for (leaf_fields, @typeInfo(JxlOrigin).@"enum".fields) |leaf, mine| {
			if (leaf.value != mine.value) @compileError("libjxlz renumbered JxlValidationOrigin");
		}
	};
}

/// libjxlz's finding detail (since 439bbf1b), mirrored like `JxlOrigin`; the
/// test below fails to compile when libjxlz appends a value.
pub const JxlDetail = enum(i32) {
	none = 0,
	par2 = 1,
	zero_fill = 2,
	codestream_box_overrun = 3,
	jxlp_out_of_order = 4,
	/// jhgm gain-map bundles (libjxlz f4d89821, validate 2026-11-29); the
	/// layout follows libjxl's reader, not normative text.
	jhgm_bundle_overrun = 5,
	jhgm_color_encoding = 6,
	in_gain_map = 7,
	jhgm_no_gain_map = 8,
	/// jxli frame-index boxes (libjxlz 50fd4022 and 1fccbd1e, validate
	/// 2026-11-29); the layout follows libjxl's writer.
	jxli_syntax = 9,
	jxli_frame_mismatch = 10,
	jxli_after_codestream = 11,
};

test "JxlDetail mirrors libjxlz's detail enum exactly" {
	comptime if (with_jxl) {
		const leaf_fields = @typeInfo(libjxlz.ffi.decode.JxlValidationDetail).@"enum".fields;
		if (leaf_fields.len != @typeInfo(JxlDetail).@"enum".fields.len)
			@compileError("libjxlz changed JxlValidationDetail; classify the new detail in originFor");
		for (leaf_fields, @typeInfo(JxlDetail).@"enum".fields) |leaf, mine| {
			if (leaf.value != mine.value) @compileError("libjxlz renumbered JxlValidationDetail");
		}
	};
}

/// The text a finding carries for libjxlz's detail, or null for none. The
/// switch is exhaustive, so a new detail does not compile until described.
pub fn detailText(detail: JxlDetail) ?[]const u8 {
	return switch (detail) {
		.none => null,
		.par2 => "trailing bytes begin with a PAR2 packet (PAR2\\0PKT)",
		.zero_fill => "trailing bytes are all zero",
		.codestream_box_overrun => "the final codestream box declares more bytes than the input holds, yet its codestream decodes completely",
		.jxlp_out_of_order => "jxlp fragments are out of index order in a version-1 container; they are reassembled in index order",
		.jhgm_bundle_overrun => "a jhgm gain-map bundle length runs past its box, or a fixed field does not fit (layout per libjxl's reader)",
		.jhgm_color_encoding => "the jhgm gain-map color encoding does not parse within its bytes (layout per libjxl's reader)",
		.in_gain_map => "in the gain-map codestream or compressed ICC inside a jhgm box",
		.jhgm_no_gain_map => "a jhgm box whose lengths all fit holds no gain-map codestream (layout per libjxl's reader)",
		.jxli_syntax => "a jxli frame index breaks its grammar: an overlong or non-minimal varint, no entries, fields past the box, or bytes after the last entry (layout per libjxl's writer)",
		.jxli_frame_mismatch => "a jxli frame index does not match the decoded frames: an offset misses a frame group start, the first entry is not frame 0, or the frame counts do not add up (layout per libjxl's writer)",
		.jxli_after_codestream => "the trailing bytes are one complete jxli box whose index matches the frames, as libjxl appends when frame indexing is on without a container",
	};
}

/// The origin libjxlz's rule gives a code and detail (its validationOrigin),
/// or null for a code this mapping does not know. A detail outside a code's
/// pairing keeps the code's own origin, as there.
pub fn originFor(raw_code: i32, detail: JxlDetail) ?JxlOrigin {
	return switch (raw_code) {
		1, 9...18, 20...23 => .fail,
		4...8 => .none,
		// A codestream box that overruns the input, yet whose codestream is
		// complete, is a writer's size error (owner, 2026-11-28).
		2 => switch (detail) {
			.codestream_box_overrun => .warn,
			.none, .par2, .zero_fill, .jxlp_out_of_order, .jhgm_bundle_overrun, .jhgm_color_encoding, .in_gain_map, .jhgm_no_gain_map, .jxli_syntax, .jxli_frame_mismatch, .jxli_after_codestream => .fail,
		},
		// jxlp fragments out of index order in a version-1 container
		// (owner, 2026-11-28: "WARN, like box sizes").
		// A jhgm box without a gain map is a writer's choice, consistent in
		// every field (validate, 2026-11-29); bundle damage is FAIL.
		3 => switch (detail) {
			.jxlp_out_of_order, .jhgm_no_gain_map => .warn,
			.none, .par2, .zero_fill, .codestream_box_overrun, .jhgm_bundle_overrun, .jhgm_color_encoding, .in_gain_map, .jxli_syntax, .jxli_frame_mismatch, .jxli_after_codestream => .fail,
		},
		// Inside a gain map, trailing bytes are never a PAR2 trailer.
		19 => switch (detail) {
			.par2 => .info,
			.none, .zero_fill, .codestream_box_overrun, .jxlp_out_of_order, .jhgm_bundle_overrun, .jhgm_color_encoding, .in_gain_map, .jhgm_no_gain_map, .jxli_syntax, .jxli_frame_mismatch, .jxli_after_codestream => .warn,
		},
		else => null,
	};
}

/// Maps a libjxlz finding by its origin, the class libjxlz assigns each code
/// and detail (since libjxlz 2cf83070; by detail too since 439bbf1b). FAIL is
/// corrupt, WARN and INFO are valid, NONE marks tool reach (unsupported or
/// inconclusive). An origin libjxlz's own rule would not give that code and
/// detail, an unknown detail, or a verdict that disagrees with the origin is
/// indeterminate, so version skew cannot manufacture a clean result.
pub fn mapJxlFindingWithOrigin(raw_verdict: i32, raw_code: i32, raw_origin: i32, raw_detail: i32) MappedFinding {
	if (raw_verdict == 0 and raw_code == 0) {
		return .{ .verdict = .valid, .code = null, .severity = .pass };
	}
	const code = jxlCode(raw_code) orelse
		return .{ .verdict = .indeterminate, .code = null, .severity = .warn };
	const inconsistent = MappedFinding{ .verdict = .indeterminate, .code = code, .severity = .warn };
	const origin = std.enums.fromInt(JxlOrigin, raw_origin) orelse return inconsistent;
	const detail = std.enums.fromInt(JxlDetail, raw_detail) orelse return inconsistent;
	if (originFor(raw_code, detail) != origin) return inconsistent;
	const mapped: MappedFinding = switch (origin) {
		.fail => .{ .verdict = .corrupt, .code = code, .severity = .fail },
		.warn => .{ .verdict = .valid, .code = code, .severity = .warn },
		.info => .{ .verdict = .valid, .code = code, .severity = .info },
		.known_defect => .{ .verdict = .known_defect, .code = code, .severity = .known_defect },
		.none => if (raw_code == 4)
			.{ .verdict = .unsupported, .code = code, .severity = .warn }
		else
			.{ .verdict = .indeterminate, .code = code, .severity = .warn },
	};
	const expected_raw_verdict: i32 = switch (mapped.verdict) {
		.valid, .known_defect => 0,
		.corrupt => 1,
		.unsupported => 2,
		.indeterminate => 3,
	};
	if (raw_verdict != expected_raw_verdict) return inconsistent;
	return mapped;
}

/// The same mapping for a record without an origin or detail, using the
/// origin libjxlz's rule assigns the code with no detail (trailing data is
/// taken as WARN).
pub fn mapJxlFinding(raw_verdict: i32, raw_code: i32) MappedFinding {
	const origin = originFor(raw_code, .none) orelse .none;
	return mapJxlFindingWithOrigin(raw_verdict, raw_code, @intFromEnum(origin), @intFromEnum(JxlDetail.none));
}

/// libjxlz's finding severity is a recoverability axis: WARNING means only
/// that decoding continues. Nonzero padding (9) and a truncated box header
/// (13) are likely damage with no known writer, so the owner's 2026-11-05
/// rule (validate TERMINOLOGY A2) makes them FAIL class whatever the
/// provider's recoverability says.
pub fn jxlFailsRegardlessOfRecovery(raw_code: i32) bool {
	return raw_code == 9 or raw_code == 13;
}
