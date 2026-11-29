//! The classic T.81 / T.87 leg of `validateAny`: per-finding verdicts and
//! the precedence that turns a report into one strict verdict. Split from
//! jpegz.zig (2026-11-29) to keep that file under the line gate; the public
//! names (`jpegz.classicFindingVerdict`, `jpegz.validateAny`) are unchanged.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jpegz = @import("jpegz.zig");
const facade = jpegz.facade;
const jpegxl = jpegz.jpegxl;
const jpeg2000 = jpegz.jpeg2000;
const validate = jpegz.validate;
const Finding = jpegz.Finding;
const FindingCode = jpegz.FindingCode;
const Severity = jpegz.Severity;
const StrictVerdict = jpegz.StrictVerdict;
const StrictValidationResult = jpegz.StrictValidationResult;

/// Classify one finding from the legacy `validate` report the way
/// `validateAny` classifies the classic T.81 / T.87 leg. Any FAIL is corrupt.
/// Recovered entropy truncation and restart faults are corrupt at every
/// severity; all-zero entropy padding is a recognized encoder defect; a
/// non-FAIL unknown marker (an unchecked codec variant) and the facade
/// meta-findings leave the file inconclusive. Everything else, including the
/// WARN-class future JFIF version, is valid.
///
/// Consumers that emit per-finding verdicts should call this instead of
/// copying the table. The switch is exhaustive, so appending a
/// `FindingCode` does not compile until it is classified here. A report's
/// overall verdict is not the worst of these labels: see
/// `classifyClassicFindings` for the precedence `validateAny` applies.
pub fn classicFindingVerdict(code: FindingCode, severity: Severity) StrictVerdict {
	if (severity == .fail) return .corrupt;
	const by_code: StrictVerdict = switch (code) {
		.missing_eoi, .insufficient_data, .restart_marker_missing, .restart_marker_unexpected => .corrupt,
		.entropy_padding_zero_bits, .huffman_table_full_all_ones, .sequential_scan_zero_se => .known_defect,
		.unknown_marker, .unrecognized_container, .jxl_validator_unavailable, .scan_not_judged => .indeterminate,
		.jfif_version_unchecked, .sof_component_id_duplicate, .huffman_tables_missing, .dnl_misplaced, .differential_frame_without_dhp, .missing_soi, .missing_sof, .truncated_stream, .bad_marker_length, .duplicate_sof, .extraneous_bytes_before_marker,
		.entropy_fill_bytes, .invalid_sof_precision, .huffman_table_corrupt, .quantization_table_corrupt,
		.arithmetic_table_corrupt, .sof_component_count_invalid, .sos_component_mismatch,
		.dct_coefficient_overflow, .entropy_decode_invalid, .progressive_scan_invalid, .adobe_app14_conflicts_jfif, .invalid_dimensions,
		.entropy_padding_not_ones, .sequential_scan_invalid, .jfif_metadata_invalid, .sof_sampling_invalid,
		.lossless_predictor_invalid, .lossless_pointtransform_invalid, .jpegls_invalid_run_mode,
		.jpegls_context_table_invalid, .jpegls_golomb_code_invalid, .jpegls_padding_not_zeros, .jpegls_mapping_table_undefined, .jpegls_mapping_with_point_transform, .jpegls_mapping_table_invalid, .jpegls_maxval_derivation, .jpegls_point_transform_overflow, .jpegls_sample_interleave_subsampled, .jp2_invalid_signature, .jp2_invalid_codestream,
		.jp2_bad_progression_order, .jp2_tile_decode_failed, .jp2_codeblock_decode_failed,
		.jp2_unsupported_marker_ignored, .jp2_invalid_siz, .jxl_invalid_signature, .jxl_truncated,
		.jxl_malformed, .jxl_unsupported_feature, .jxl_resource_limit, .jxl_out_of_memory,
		.jxl_invalid_argument, .jxl_unclassified_decoder_error, .jxl_nonzero_padding,
		.jxl_invalid_context_map, .jxl_invalid_ma_tree, .jxl_invalid_ans_state, .jxl_truncated_box_header,
		.jxl_invalid_ac_nonzero_count, .jxl_invalid_hybrid_uint_config, .jxl_invalid_histogram,
		.jxl_invalid_icc_symbol, .jxl_invalid_modular_transform, .jxl_trailing_data,
		.jxl_invalid_coefficient_order, .jxl_invalid_patch, .jxl_invalid_ac_strategy, .jxl_invalid_toc_permutation, .arithmetic_coding_used, .twelve_bit_precision, .sixteen_bit_lossless,
		.progressive_scan_count, .embedded_thumbnail_present, .exif_metadata_present, .icc_profile_present,
		.jp2_uses_9x7_wavelet, .jp2_uses_5x3_wavelet, .jfif_metadata_present, .xmp_metadata_present,
		.photoshop_irb_present, .trailing_data_after_eoi, .jp2_packets_under_read, .entropy_over_read,
		.entropy_under_read, .coding_pass_overflow, .jp2_packets_walked_to_end, .zero_bitplane_overflow,
		.packed_headers_mismatch, .jp2_trailing_bytes, .segmentation_symbol_mismatch, .profile_violation,
		.reversible_exponent_mismatch, .cblk_contribution_ends_ff, .sos_table_selector_invalid,
		.adobe_color_transform_undefined, .lossless_sample_out_of_range,
		=> .valid,
	};
	// A finding emitted as part of an admitted known defect classifies by its
	// severity unless its code is corrupt class (validate ruling 2026-11-06).
	if (severity == .known_defect and by_code != .corrupt) return .known_defect;
	return by_code;
}

/// Translate the severity-rated T.81 / T.87 report into the family-wide
/// classified result, so a caller reading `validateAny` never has to know which
/// leg answered. Each finding is classified by `classicFindingVerdict`. Corrupt
/// wins, then a known defect: an unsupported or inconclusive check describes
/// the tool's reach, not the file, so it never hides a recognized producer
/// defect (validate, 2026-11-05). Other inconclusive findings only replace an
/// otherwise valid result.
fn classifyClassicFindings(initial: StrictVerdict, findings: []const Finding) StrictVerdict {
	var verdict = initial;
	var known_defect = false;
	var unchecked_marker = false;
	for (findings) |finding| {
		switch (classicFindingVerdict(finding.code, finding.severity)) {
			.corrupt => verdict = .corrupt,
			.known_defect => known_defect = true,
			.indeterminate => unchecked_marker = true,
			.valid, .unsupported => {},
		}
	}
	if (verdict == .corrupt) return .corrupt;
	if (known_defect) return .known_defect;
	if (unchecked_marker and verdict == .valid) return .indeterminate;
	return verdict;
}

fn strictFromReport(
    allocator: Allocator,
    data: []const u8,
) error{OutOfMemory}!StrictValidationResult {
    var report = try validate(allocator, data);
    defer report.deinit(allocator);

    var result = StrictValidationResult{
        .verdict = if (report.overall == .fail) .corrupt else switch (report.codec_check) {
            .decoded => .valid,
            .unsupported => .unsupported,
            .not_run => .indeterminate,
            .failed => .corrupt,
        },
        .format = .jpeg,
        .variant = report.variant,
        .width = report.width,
        .height = report.height,
    };
    errdefer result.deinit(allocator);
    try result.findings.ensureTotalCapacity(allocator, report.findings.items.len);
    result.verdict = classifyClassicFindings(result.verdict, report.findings.items);
    for (report.findings.items) |finding| {
		const offset: ?u64 = if (finding.offset) |value|
			(if (value <= data.len) value else null)
		else
			null;
		const detail = if (finding.offset != null and offset == null)
			try std.fmt.allocPrint(allocator, "{s}{s}Reported position {d} beyond input length {d}.",
				.{ finding.detail orelse "", if (finding.detail != null) " " else "", finding.offset.?, data.len })
		else if (finding.detail) |value|
			try allocator.dupe(u8, value)
		else
			null;
        result.findings.appendAssumeCapacity(.{
            .source = .jpegz,
            .leaf_code = @intFromEnum(finding.code),
            .code = finding.code,
            .severity = finding.severity,
            .offset = offset,
			.host_offset = offset,
            .offset_is_exact = finding.offset_is_exact and offset != null and offset.? < data.len,
            .detail = detail,
        });
    }
    return result;
}

/// Validate any JPEG-family container in one call, dispatching on the magic
/// number to the validator that owns it: T.81/T.87 to jpegz's own cleanroom
/// walker, T.800 to jp2z, and ISO/IEC 18181 to libjxlz. Every leg answers in
/// the same `StrictValidationResult` vocabulary, which is the entire point of
/// the facade — a consumer gets the whole family without linking three
/// libraries or reconciling three finding registries.
///
/// Unrecognized input is `.indeterminate` with `unrecognized_container`, never
/// `.valid` (a false negative for every foreign byte string) and never
/// `.corrupt` (unrecognized bytes are not evidence of damage).
pub fn validateAny(
    allocator: Allocator,
    data: []const u8,
) error{OutOfMemory}!StrictValidationResult {
    return switch (facade.sniff(data)) {
        .jpeg => strictFromReport(allocator, data),
        .jpeg2000 => jpeg2000.strictValidate(allocator, data),
        .jpeg_xl => jpegxl.validate(allocator, data, jpegxl.default_options),
        .unknown => if (facade.damagedSoiSegments(data)) |segments| blk: {
			// The rest of the stream is unmistakably JPEG, so the damaged SOI
			// is corruption at offset 0, not an unrecognized container.
			var result = StrictValidationResult{ .verdict = .corrupt, .format = .jpeg };
			errdefer result.deinit(allocator);
			const detail = try std.fmt.allocPrint(allocator,
				"SOI (FF D8) is damaged: found {X:0>2} {X:0>2}; JPEG identity from {d} complete marker segments from offset 2",
				.{ data[0], data[1], segments });
			errdefer allocator.free(detail);
			try result.findings.append(allocator, .{
				.source = .jpegz,
				.leaf_code = @intFromEnum(FindingCode.missing_soi),
				.code = .missing_soi,
				.severity = .fail,
				.offset = 0,
				.host_offset = 0,
				.detail = detail,
			});
			break :blk result;
		} else blk: {
            var result = StrictValidationResult{ .verdict = .indeterminate, .format = .unknown };
            errdefer result.deinit(allocator);
            try result.findings.append(allocator, .{
                .source = .jpegz,
                .leaf_code = @intFromEnum(FindingCode.unrecognized_container),
                .code = .unrecognized_container,
                .severity = .warn,
            });
            break :blk result;
        },
    };
}

test "classic per-finding verdict covers every code and severity" {
	// Independent literal expectation: the only non-valid codes below FAIL.
	const corrupt_codes = [_]FindingCode{ .missing_eoi, .insufficient_data, .restart_marker_missing, .restart_marker_unexpected };
	// A future JFIF version is a WARN-class deviation (validate, 2026-11-05),
	// so it no longer leaves the file inconclusive.
	const indeterminate_codes = [_]FindingCode{ .unknown_marker, .unrecognized_container, .jxl_validator_unavailable, .scan_not_judged };
	const severities = [_]Severity{ .pass, .info, .warn, .fail, .known_defect };
	inline for (@typeInfo(FindingCode).@"enum".fields) |field| {
		const code: FindingCode = @enumFromInt(field.value);
		const listed_corrupt = std.mem.indexOfScalar(FindingCode, &corrupt_codes, code) != null;
		const listed_indeterminate = std.mem.indexOfScalar(FindingCode, &indeterminate_codes, code) != null;
		for (severities) |severity| {
			const expected: StrictVerdict = if (severity == .fail or listed_corrupt)
				.corrupt
			else if (severity == .known_defect or code == .entropy_padding_zero_bits or code == .huffman_table_full_all_ones or code == .sequential_scan_zero_se)
				.known_defect
			else if (listed_indeterminate)
				.indeterminate
			else
				.valid;
			const actual = classicFindingVerdict(code, severity);
			if (expected != actual) {
				std.debug.print("{s}/{s}: expected {s}, got {s}\n", .{ field.name, @tagName(severity), @tagName(expected), @tagName(actual) });
				return error.TestUnexpectedResult;
			}
			// A report holding only this finding folds to the same verdict,
			// with the initial verdict strictFromReport derives from it.
			const initial: StrictVerdict = if (severity == .fail) .corrupt else .valid;
			try std.testing.expectEqual(expected, classifyClassicFindings(initial, &.{.{ .severity = severity, .code = code }}));
		}
	}
}

test "classic finding precedence is independent of finding order" {
	const Case = struct { initial: StrictVerdict, other: FindingCode, severity: Severity, expected: StrictVerdict };
	const cases = [_]Case{
		.{ .initial = .valid, .other = .entropy_padding_zero_bits, .severity = .warn, .expected = .known_defect },
		// A known defect outranks inconclusive reach (validate, 2026-11-05).
		.{ .initial = .unsupported, .other = .entropy_padding_zero_bits, .severity = .warn, .expected = .known_defect },
		.{ .initial = .indeterminate, .other = .entropy_padding_zero_bits, .severity = .warn, .expected = .known_defect },
		.{ .initial = .valid, .other = .adobe_app14_conflicts_jfif, .severity = .warn, .expected = .valid },
		.{ .initial = .valid, .other = .insufficient_data, .severity = .warn, .expected = .corrupt },
		.{ .initial = .corrupt, .other = .quantization_table_corrupt, .severity = .fail, .expected = .corrupt },
	};
	for (cases) |case| {
		const notice = Finding{ .severity = .warn, .code = .jfif_version_unchecked };
		const other = Finding{ .severity = case.severity, .code = case.other };
		try std.testing.expectEqual(case.expected, classifyClassicFindings(case.initial, &.{ notice, other }));
		try std.testing.expectEqual(case.expected, classifyClassicFindings(case.initial, &.{ other, notice }));
	}
	try std.testing.expectEqual(StrictVerdict.unsupported,
		classifyClassicFindings(.unsupported, &.{.{ .severity = .info, .code = .unknown_marker }}));
}
