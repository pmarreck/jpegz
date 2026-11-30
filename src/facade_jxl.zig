//! JPEG XL validation through libjxlz: runs the validator and translates its
//! scalar result and per-finding callbacks (split from facade_validation.zig).

const std = @import("std");
const libjxlz = @import("libjxlz");
const with_jxl = @import("facade_validation.zig").with_jxl;
const Severity = @import("facade_validation.zig").Severity;
const FindingCode = @import("facade_validation.zig").FindingCode;
const StrictVerdict = @import("facade_validation.zig").StrictVerdict;
const StrictFinding = @import("facade_validation.zig").StrictFinding;
const StrictValidationResult = @import("facade_validation.zig").StrictValidationResult;
const MappedFinding = @import("facade_validation.zig").MappedFinding;
const jxlCode = @import("facade_jxl_map.zig").jxlCode;
const JxlOrigin = @import("facade_jxl_map.zig").JxlOrigin;
const JxlDetail = @import("facade_jxl_map.zig").JxlDetail;
const mapJxlFindingWithOrigin = @import("facade_jxl_map.zig").mapJxlFindingWithOrigin;
const mapJxlFinding = @import("facade_jxl_map.zig").mapJxlFinding;
const depth_mod = @import("facade_jxl_depth.zig");
const detailText = @import("facade_jxl_map.zig").detailText;
const jxlFailsRegardlessOfRecovery = @import("facade_jxl_map.zig").jxlFailsRegardlessOfRecovery;
const JxlOptions = @import("facade_validation.zig").JxlOptions;
const JxlLeafFindingCode = @import("facade_validation.zig").JxlLeafFindingCode;
const jxlLeafCode = @import("facade_validation.zig").jxlLeafCode;

const JxlReportedFinding = struct {
	raw_verdict: i32,
	raw_code: i32,
	raw_severity: i32,
	/// libjxlz's origin; null for records that predate it.
	raw_origin: ?i32 = null,
	/// libjxlz's detail (0, none, for records that predate it).
	raw_detail: i32 = 0,
	offset: u64,
	host_offset: u64,
	exact: bool,
};

const JxlVerdictState = struct {
	saw_corrupt: bool = false,
	saw_indeterminate: bool = false,
	saw_unsupported: bool = false,

	fn observe(self: *@This(), mapped: MappedFinding) void {
		if (mapped.verdict == .indeterminate) self.saw_indeterminate = true;
		if (mapped.verdict == .corrupt) self.saw_corrupt = true;
		if (mapped.verdict == .unsupported) self.saw_unsupported = true;
	}

	fn finish(self: @This(), scalar: MappedFinding) StrictVerdict {
		if (self.saw_corrupt or scalar.verdict == .corrupt) return .corrupt;
		if (self.saw_indeterminate or scalar.verdict == .indeterminate) return .indeterminate;
		if (self.saw_unsupported) return .unsupported;
		return scalar.verdict;
	}
};

fn translateJxlFinding(raw: JxlReportedFinding, input_size: usize, host_base: u64) StrictFinding {
	const mapped = if (raw.raw_origin) |origin|
		mapJxlFindingWithOrigin(raw.raw_verdict, raw.raw_code, origin, raw.raw_detail)
	else
		mapJxlFinding(raw.raw_verdict, raw.raw_code);
	const offset: ?u64 = if (raw.offset <= input_size) raw.offset else null;
	const host_offset: ?u64 = host: {
		if (offset == null) break :host null;
		const translated = std.math.add(u64, host_base, raw.offset) catch break :host null;
		break :host if (translated == raw.host_offset) raw.host_offset else null;
	};
	return .{
		.source = .libjxlz,
		.leaf_code = @bitCast(raw.raw_code),
		.code = mapped.code,
		// A WARN or INFO origin sets the severity; recoverability does not.
		.severity = if (mapped.verdict == .indeterminate)
			.warn
		else if (jxlFailsRegardlessOfRecovery(raw.raw_code))
			.fail
		else if (mapped.verdict == .valid or mapped.verdict == .known_defect)
			mapped.severity
		else switch (raw.raw_severity) {
			1 => .warn,
			2 => .fail,
			else => mapped.severity,
		},
		.is_assessed = raw.raw_severity == 1 or raw.raw_severity == 2,
		.offset = offset,
		.host_offset = host_offset,
		.offset_is_exact = raw.exact and offset != null and host_offset != null,
	};
}

/// `finding` with the text of libjxlz's detail, owned by `allocator` as
/// StrictValidationResult.deinit expects; an unknown detail adds none.
fn withDetail(allocator: std.mem.Allocator, finding: StrictFinding, raw_detail: i32) error{OutOfMemory}!StrictFinding {
	var out = finding;
	const detail = std.enums.fromInt(JxlDetail, raw_detail) orelse return out;
	if (detailText(detail)) |text| out.detail = try allocator.dupe(u8, text);
	return out;
}

fn validateJxlWithFindings(
    allocator: std.mem.Allocator,
    data: []const u8,
    original_options: JxlOptions,
) error{OutOfMemory}!StrictValidationResult {
    const api = libjxlz.ffi.decode;
    const Callback = @TypeOf(original_options.finding_callback);
    const Collector = struct {
        allocator: std.mem.Allocator,
        findings: *std.ArrayList(StrictFinding),
        prior_callback: Callback,
        prior_opaque: ?*anyopaque,
		input_size: usize,
		host_base: u64,
        out_of_memory: bool = false,
		verdict_state: JxlVerdictState = .{},

        fn collect(context: ?*anyopaque, finding: *const api.JxlValidationFinding) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            const raw_verdict: i32 = @intCast(@intFromEnum(finding.verdict));
            const raw_code: i32 = @intCast(@intFromEnum(finding.code));
            const raw_severity: i32 = @intCast(@intFromEnum(finding.severity));
            const raw_origin: i32 = @intCast(@intFromEnum(finding.origin));
            const raw_detail: i32 = @intCast(@intFromEnum(finding.detail));
            const mapped = mapJxlFindingWithOrigin(raw_verdict, raw_code, raw_origin, raw_detail);
			self.verdict_state.observe(mapped);
            const translated = withDetail(self.allocator, translateJxlFinding(.{
				.raw_verdict = raw_verdict,
				.raw_code = raw_code,
				.raw_severity = raw_severity,
				.raw_origin = raw_origin,
				.raw_detail = raw_detail,
                .offset = finding.byte_offset,
                .host_offset = finding.host_byte_offset,
                .exact = finding.offset_is_exact != 0,
            }, self.input_size, self.host_base), raw_detail) catch {
                self.out_of_memory = true;
                if (self.prior_callback) |callback| callback(self.prior_opaque, finding);
                return;
            };
            self.findings.append(self.allocator, translated) catch {
                if (translated.detail) |d| self.allocator.free(d);
                self.out_of_memory = true;
            };
            if (self.prior_callback) |callback| callback(self.prior_opaque, finding);
        }
    };

    var result = StrictValidationResult{
        .verdict = .valid,
        .format = .jpeg_xl,
        .variant = .jpeg_xl,
    };
    errdefer result.deinit(allocator);

    var options = original_options;
    var collector = Collector{
        .allocator = allocator,
        .findings = &result.findings,
        .prior_callback = options.finding_callback,
        .prior_opaque = options.finding_opaque,
		.input_size = data.len,
		.host_base = options.host_byte_offset,
    };
    options.finding_callback = Collector.collect;
    options.finding_opaque = &collector;
    // The achieved-depth report, written on every return; a caller's own
    // target is honored and read back.
    const DepthReport = libjxlz.ffi.decode.JxlValidationDepth;
    var own_depth = DepthReport{ .struct_size = @sizeOf(DepthReport), .tier = .JXL_VALIDATION_DEPTH_NONE, .unchecked = 0 };
    if (options.depth == null) options.depth = &own_depth;
    const depth = options.depth.?;

    const leaf = libjxlz.validation.validate(data, options);
    if (collector.out_of_memory) return error.OutOfMemory;

    const raw_verdict: i32 = @intCast(@intFromEnum(leaf.verdict));
    const raw_code: i32 = @intCast(@intFromEnum(leaf.code));
    const raw_origin: i32 = @intCast(@intFromEnum(leaf.origin));
    const raw_detail: i32 = @intCast(@intFromEnum(leaf.detail));
    const mapped = mapJxlFindingWithOrigin(raw_verdict, raw_code, raw_origin, raw_detail);
    result.verdict = collector.verdict_state.finish(mapped);
    result.frames_validated = leaf.frames_validated;
    result.decode_complete = leaf.decode_complete != 0;
    if (depth.struct_size >= @sizeOf(DepthReport)) depth_mod.apply(&result, depth_mod.map(depth.tier, depth.unchecked, leaf.decode_complete != 0));
    result.reported_finding_count = leaf.finding_count;
    result.reported_warning_count = leaf.warning_count;
    result.reported_observation_count = leaf.observation_count;

    // Options rejected before callback setup can report only a scalar finding.
    // Preserve that diagnostic even when no callback ran.
    if (result.findings.items.len == 0 and raw_code != 0) {
        const raw_severity: i32 = @intCast(@intFromEnum(leaf.severity));
        const finding = try withDetail(allocator, translateJxlFinding(.{
			.raw_verdict = raw_verdict,
			.raw_code = raw_code,
			.raw_severity = raw_severity,
			.raw_origin = raw_origin,
			.raw_detail = raw_detail,
            .offset = leaf.byte_offset,
            .host_offset = leaf.host_byte_offset,
            .exact = leaf.offset_is_exact != 0,
        }, data.len, original_options.host_byte_offset), raw_detail);
        result.findings.append(allocator, finding) catch |err| {
            if (finding.detail) |d| allocator.free(d);
            return err;
        };
    }
    return result;
}

/// Runs libjxlz strict validation and preserves its verdict, code, and offsets.
pub fn validateJxl(
    allocator: std.mem.Allocator,
    data: []const u8,
    options: JxlOptions,
) error{OutOfMemory}!StrictValidationResult {
    // Comptime-known, so the disabled build never analyzes the libjxlz call
    // below — which is the whole point: analyzing it is what pulls in Brotli.
    if (!with_jxl) {
        var stub = StrictValidationResult{
            .verdict = .indeterminate,
            .format = .jpeg_xl,
            .variant = .jpeg_xl,
        };
        errdefer stub.deinit(allocator);
        try stub.findings.append(allocator, .{
            .source = .jpegz,
            .leaf_code = @intFromEnum(FindingCode.jxl_validator_unavailable),
            .code = .jxl_validator_unavailable,
            .severity = .warn,
        });
        return stub;
    }
    if (comptime @hasField(JxlOptions, "finding_callback")) {
        return validateJxlWithFindings(allocator, data, options);
    }
    const leaf = libjxlz.validation.validate(data, options);
    const raw_verdict: i32 = @intCast(@intFromEnum(leaf.verdict));
    const raw_code: i32 = @intCast(@intFromEnum(leaf.code));
    const raw_origin: i32 = @intCast(@intFromEnum(leaf.origin));
    const raw_detail: i32 = @intCast(@intFromEnum(leaf.detail));
    const mapped = mapJxlFindingWithOrigin(raw_verdict, raw_code, raw_origin, raw_detail);
    var result = StrictValidationResult{
        .verdict = mapped.verdict,
        .format = .jpeg_xl,
        .variant = .jpeg_xl,
        .frames_validated = leaf.frames_validated,
    };
    errdefer result.deinit(allocator);
    if (raw_code != 0) {
        const finding = try withDetail(allocator, translateJxlFinding(.{
			.raw_verdict = raw_verdict,
			.raw_code = raw_code,
			.raw_severity = 0,
			.raw_origin = raw_origin,
			.raw_detail = raw_detail,
            .offset = leaf.byte_offset,
            .host_offset = leaf.host_byte_offset,
            .exact = leaf.offset_is_exact != 0,
        }, data.len, options.host_byte_offset), raw_detail);
        result.findings.append(allocator, finding) catch |err| {
            if (finding.detail) |d| allocator.free(d);
            return err;
        };
    }
    return result;
}

test "JXL reported locations distinguish stream bounds, host bases and approximate anchors" {
	const Case = struct { offset: u64, host: u64, base: u64 = 1000, exact: bool, want_offset: ?u64, want_host: ?u64, want_exact: bool };
	const cases = [_]Case{
		.{ .offset = 14, .host = 1014, .exact = false, .want_offset = 14, .want_host = 1014, .want_exact = false },
		.{ .offset = 14, .host = 1014, .exact = true, .want_offset = 14, .want_host = 1014, .want_exact = true },
		.{ .offset = 20, .host = 1020, .exact = true, .want_offset = 20, .want_host = 1020, .want_exact = true },
		.{ .offset = 21, .host = 1021, .exact = true, .want_offset = null, .want_host = null, .want_exact = false },
		.{ .offset = 14, .host = 1015, .exact = true, .want_offset = 14, .want_host = null, .want_exact = false },
		.{ .offset = 14, .host = std.math.maxInt(u64), .base = std.math.maxInt(u64) - 2, .exact = false, .want_offset = 14, .want_host = null, .want_exact = false },
		.{ .offset = std.math.maxInt(u64), .host = std.math.maxInt(u64), .exact = true, .want_offset = null, .want_host = null, .want_exact = false },
	};
	for (cases) |case| {
		const finding = translateJxlFinding(.{
			.raw_verdict = 1, .raw_code = 17, .raw_severity = 0,
			.offset = case.offset, .host_offset = case.host, .exact = case.exact,
		}, 20, case.base);
		try std.testing.expectEqual(case.want_offset, finding.offset);
		try std.testing.expectEqual(case.want_host, finding.host_offset);
		try std.testing.expectEqual(case.want_exact, finding.offset_is_exact);
		try std.testing.expect(!finding.is_assessed);
		try std.testing.expectEqual(@as(u32, 17), finding.leaf_code);
	}
	const truncated = translateJxlFinding(.{
		.raw_verdict = 1, .raw_code = 2, .raw_severity = 0,
		.offset = 20, .host_offset = 1020, .exact = false,
	}, 20, 1000);
	try std.testing.expectEqual(FindingCode.jxl_truncated, truncated.code.?);
	try std.testing.expectEqual(@as(u32, 2), truncated.leaf_code);
}

test "ICC facade treatment preserves unresolved provider assessment" {
	if (!with_jxl) return error.SkipZigTest;
	const LeafSeverity = @FieldType(libjxlz.ffi.decode.JxlValidationFinding, "severity");
	const warning = @intFromEnum(LeafSeverity.JXL_VALIDATION_SEVERITY_WARNING);
	const hard_error = @intFromEnum(LeafSeverity.JXL_VALIDATION_SEVERITY_ERROR);
	const assessments = [_]i32{
		@intFromEnum(LeafSeverity.JXL_VALIDATION_SEVERITY_NONE),
		warning,
		hard_error,
		@intFromEnum(LeafSeverity.JXL_VALIDATION_SEVERITY_UNASSESSED),
		-1, 4, std.math.maxInt(i32),
	};
	for (assessments) |assessment| {
		const assessed = assessment == warning or assessment == hard_error;
		const finding = translateJxlFinding(.{
			.raw_verdict = 1, .raw_code = 17, .raw_severity = @intCast(assessment),
			.offset = 14, .host_offset = 1014, .exact = false,
		}, 20, 1000);
		try std.testing.expect(finding.code != null);
		try std.testing.expectEqual(@as(u32, 197), @intFromEnum(finding.code.?));
		try std.testing.expectEqual(assessed, finding.is_assessed);
		try std.testing.expectEqual(if (assessment == warning) Severity.warn else .fail, finding.severity);
		try std.testing.expect(!finding.offset_is_exact);
		for ([_]i32{ 0, 2, 3 }) |raw_verdict| {
			const inconsistent = translateJxlFinding(.{
				.raw_verdict = raw_verdict, .raw_code = 17, .raw_severity = @intCast(assessment),
				.offset = 14, .host_offset = 1014, .exact = false,
			}, 20, 1000);
			try std.testing.expectEqual(Severity.warn, inconsistent.severity);
			try std.testing.expectEqual(assessed, inconsistent.is_assessed);
			try std.testing.expectEqual(@as(u32, 17), inconsistent.leaf_code);
			try std.testing.expectEqual(@as(u32, 197), @intFromEnum(inconsistent.code.?));
		}
	}
}

test "inconsistent JXL callback pairs cannot be erased by a clean scalar result" {
	for ([_]i32{ 15, 16, 17, 999 }) |raw_code| {
		for (0..4) |raw_verdict| {
			var state = JxlVerdictState{};
			state.observe(mapJxlFinding(@intCast(raw_verdict), raw_code));
			const expected: StrictVerdict = if (raw_code != 999 and raw_verdict == 1) .corrupt else .indeterminate;
			try std.testing.expectEqual(expected, state.finish(mapJxlFinding(0, 0)));
		}
	}
	for ([_]bool{ false, true }) |reverse| {
		const bad = mapJxlFinding(1, 2);
		const incomplete = mapJxlFinding(0, 15);
		var state = JxlVerdictState{};
		state.observe(if (reverse) bad else incomplete);
		state.observe(if (reverse) incomplete else bad);
		try std.testing.expectEqual(StrictVerdict.corrupt, state.finish(mapJxlFinding(0, 0)));
	}
}

test "indeterminate JXL callback cannot downgrade a corrupt scalar" {
	var state = JxlVerdictState{};
	state.observe(mapJxlFinding(0, 17));
	try std.testing.expectEqual(StrictVerdict.corrupt, state.finish(mapJxlFinding(1, 2)));
}

test "JXL callback and scalar outcomes classify the complete cross product" {
	const outcomes = [_]MappedFinding{
		mapJxlFinding(0, 0), // Valid.
		mapJxlFinding(1, 2), // Proven truncation.
		mapJxlFinding(2, 4), // Unsupported.
		mapJxlFinding(3, 5), // Indeterminate resource limit.
		mapJxlFinding(0, 17), // Inconsistent recognized cause.
		mapJxlFinding(0, 999), // Unknown cause.
	};
	const expected = [_][6]StrictVerdict{
		.{ .valid, .corrupt, .unsupported, .indeterminate, .indeterminate, .indeterminate },
		.{ .corrupt, .corrupt, .corrupt, .corrupt, .corrupt, .corrupt },
		.{ .unsupported, .corrupt, .unsupported, .indeterminate, .indeterminate, .indeterminate },
		.{ .indeterminate, .corrupt, .indeterminate, .indeterminate, .indeterminate, .indeterminate },
		.{ .indeterminate, .corrupt, .indeterminate, .indeterminate, .indeterminate, .indeterminate },
		.{ .indeterminate, .corrupt, .indeterminate, .indeterminate, .indeterminate, .indeterminate },
	};
	for (outcomes, 0..) |callback, i| {
		const empty = JxlVerdictState{};
		try std.testing.expectEqual(callback.verdict, empty.finish(callback));
		for (outcomes, 0..) |scalar, j| {
			var state = JxlVerdictState{};
			state.observe(callback);
			try std.testing.expectEqual(expected[i][j], state.finish(scalar));
			state.observe(callback);
			try std.testing.expectEqual(expected[i][j], state.finish(scalar));

			var reversed = JxlVerdictState{};
			reversed.observe(scalar);
			reversed.observe(callback);
			try std.testing.expectEqual(expected[i][j], reversed.finish(outcomes[0]));
			for (outcomes) |last| {
				var sequential = JxlVerdictState{};
				sequential.observe(callback);
				sequential.observe(scalar);
				var inner = JxlVerdictState{};
				inner.observe(scalar);
				const grouped = MappedFinding{ .verdict = inner.finish(last), .code = null, .severity = .warn };
				var outer = JxlVerdictState{};
				outer.observe(callback);
				try std.testing.expectEqual(sequential.finish(last), outer.finish(grouped));
			}
		}
	}
}

test "every pinned libjxlz finding code round-trips through StrictFinding as a typed leaf code" {
	if (!with_jxl) return error.SkipZigTest;
	for (std.enums.values(JxlLeafFindingCode)) |leaf| {
		const raw: i32 = @intFromEnum(leaf);
		const finding = translateJxlFinding(.{
			.raw_verdict = 1, .raw_code = raw, .raw_severity = 2,
			.offset = 0, .host_offset = 0, .exact = false,
		}, 20, 0);
		try std.testing.expectEqual(@as(u32, @bitCast(raw)), finding.leaf_code);
		try std.testing.expectEqual(@as(?JxlLeafFindingCode, leaf), jxlLeafCode(finding));
		// A repin that adds a leaf code fails here until jpegz maps it.
		if (raw != 0) try std.testing.expect(jxlCode(raw) != null);
	}
	// Controls: codes outside the pinned enum keep their raw leaf_code but
	// have no typed value, and another leaf's in-range code is not a libjxlz code.
	for ([_]i32{ -1, 999, std.math.maxInt(i32) }) |raw| {
		const finding = translateJxlFinding(.{
			.raw_verdict = 1, .raw_code = raw, .raw_severity = 2,
			.offset = 0, .host_offset = 0, .exact = false,
		}, 20, 0);
		try std.testing.expectEqual(@as(u32, @bitCast(raw)), finding.leaf_code);
		try std.testing.expectEqual(@as(?JxlLeafFindingCode, null), jxlLeafCode(finding));
	}
	var other = translateJxlFinding(.{
		.raw_verdict = 1, .raw_code = 3, .raw_severity = 2,
		.offset = 0, .host_offset = 0, .exact = false,
	}, 20, 0);
	other.source = .jp2z;
	try std.testing.expectEqual(@as(?JxlLeafFindingCode, null), jxlLeafCode(other));
}

test "libjxlz's origin rule agrees with the facade for every code and detail" {
	if (!with_jxl) return error.SkipZigTest;
	const api = libjxlz.ffi.decode;
	for (std.enums.values(api.JxlValidationFindingCode)) |leaf| {
		const raw_code: i32 = @intFromEnum(leaf);
		if (raw_code == 0) continue;
		for (std.enums.values(api.JxlValidationDetail)) |detail| {
			const origin = api.validationOrigin(leaf, detail);
			const raw_origin: i32 = @intFromEnum(origin);
			const raw_verdict: i32 = switch (origin) {
				.JXL_VALIDATION_ORIGIN_FAIL => 1,
				.JXL_VALIDATION_ORIGIN_WARN, .JXL_VALIDATION_ORIGIN_INFO, .JXL_VALIDATION_ORIGIN_KNOWN_DEFECT => 0,
				.JXL_VALIDATION_ORIGIN_NONE => if (raw_code == 4) 2 else 3,
			};
			const mapped = mapJxlFindingWithOrigin(raw_verdict, raw_code, raw_origin, @intFromEnum(detail));
			try std.testing.expect(mapped.code != null);
			const expected: StrictVerdict = switch (origin) {
				.JXL_VALIDATION_ORIGIN_FAIL => .corrupt,
				.JXL_VALIDATION_ORIGIN_WARN, .JXL_VALIDATION_ORIGIN_INFO => .valid,
				.JXL_VALIDATION_ORIGIN_KNOWN_DEFECT => .known_defect,
				.JXL_VALIDATION_ORIGIN_NONE => if (raw_code == 4) .unsupported else .indeterminate,
			};
			try std.testing.expectEqual(expected, mapped.verdict);
		}
	}
	// The owner's FAIL overrides for 9 and 13 now agree with libjxlz's origin.
	for ([_]api.JxlValidationFindingCode{ .JXL_VALIDATION_FINDING_NONZERO_PADDING, .JXL_VALIDATION_FINDING_TRUNCATED_BOX_HEADER }) |code| {
		try std.testing.expectEqual(api.JxlValidationOrigin.JXL_VALIDATION_ORIGIN_FAIL, api.validationOrigin(code, .JXL_VALIDATION_DETAIL_NONE));
	}
}

test "JXL origins the rule cannot produce fail closed" {
	// Unknown origin value, FAIL with a valid verdict, trailing data as FAIL,
	// a FAIL code reported as WARN, a tool-reach code with an origin; and by
	// detail (libjxlz 439bbf1b): a truncation WARN without the box-overrun
	// detail, a malformed WARN without out-of-order jxlp, trailing data INFO
	// without PAR2, a new code reported as WARN, and an unknown detail.
	const W = @intFromEnum(JxlOrigin.warn);
	const I = @intFromEnum(JxlOrigin.info);
	const F = @intFromEnum(JxlOrigin.fail);
	const D = struct {
		const none = @intFromEnum(JxlDetail.none);
		const par2 = @intFromEnum(JxlDetail.par2);
		const overrun = @intFromEnum(JxlDetail.codestream_box_overrun);
		const out_of_order = @intFromEnum(JxlDetail.jxlp_out_of_order);
	};
	const cases = [_][4]i32{
		.{ 1, 2, 99, D.none }, .{ 0, 2, 1, D.none }, .{ 1, 19, 1, D.none }, .{ 0, 17, 2, D.none }, .{ 3, 5, 1, D.none },
		.{ 0, 2, W, D.none },  .{ 0, 2, W, D.out_of_order }, .{ 0, 3, W, D.overrun }, .{ 0, 19, I, D.none },
		.{ 0, 22, W, D.none }, .{ 1, 20, F, 99 },
	};
	for (cases) |case| {
		errdefer std.debug.print("case {any}\n", .{case});
		try std.testing.expectEqual(StrictVerdict.indeterminate, mapJxlFindingWithOrigin(case[0], case[1], case[2], case[3]).verdict);
	}
	// The pairings the rule does give.
	const overrun = mapJxlFindingWithOrigin(0, 2, W, D.overrun);
	try std.testing.expectEqual(StrictVerdict.valid, overrun.verdict);
	try std.testing.expectEqual(Severity.warn, overrun.severity);
	try std.testing.expectEqual(FindingCode.jxl_truncated, overrun.code.?);
	const out_of_order = mapJxlFindingWithOrigin(0, 3, W, D.out_of_order);
	try std.testing.expectEqual(StrictVerdict.valid, out_of_order.verdict);
	try std.testing.expectEqual(FindingCode.jxl_malformed, out_of_order.code.?);
	try std.testing.expectEqual(StrictVerdict.corrupt, mapJxlFindingWithOrigin(1, 2, F, D.none).verdict);
	try std.testing.expectEqual(StrictVerdict.corrupt, mapJxlFindingWithOrigin(1, 3, F, D.none).verdict);
	for ([_]FindingCode{ .jxl_invalid_coefficient_order, .jxl_invalid_patch, .jxl_invalid_ac_strategy, .jxl_invalid_toc_permutation }, 20..) |want, raw| {
		const m = mapJxlFindingWithOrigin(1, @intCast(raw), F, D.none);
		try std.testing.expectEqual(StrictVerdict.corrupt, m.verdict);
		try std.testing.expectEqual(Severity.fail, m.severity);
		try std.testing.expectEqual(want, m.code.?);
	}
	const par2 = mapJxlFindingWithOrigin(0, 19, @intFromEnum(JxlOrigin.info), D.par2);
	try std.testing.expectEqual(StrictVerdict.valid, par2.verdict);
	try std.testing.expectEqual(Severity.info, par2.severity);
	try std.testing.expectEqual(FindingCode.jxl_trailing_data, par2.code.?);
	const other = translateJxlFinding(.{
		.raw_verdict = 0, .raw_code = 19, .raw_severity = 1, .raw_origin = @intFromEnum(JxlOrigin.warn),
		.offset = 20, .host_offset = 20, .exact = true,
	}, 20, 0);
	try std.testing.expectEqual(Severity.warn, other.severity);
	const info = translateJxlFinding(.{
		.raw_verdict = 0, .raw_code = 19, .raw_severity = 1, .raw_origin = @intFromEnum(JxlOrigin.info),
		.raw_detail = @intFromEnum(JxlDetail.par2), .offset = 20, .host_offset = 20, .exact = true,
	}, 20, 0);
	try std.testing.expectEqual(Severity.info, info.severity);
	const modular = mapJxlFindingWithOrigin(1, 18, @intFromEnum(JxlOrigin.fail), @intFromEnum(JxlDetail.none));
	try std.testing.expectEqual(FindingCode.jxl_invalid_modular_transform, modular.code.?);
	try std.testing.expectEqual(StrictVerdict.corrupt, modular.verdict);
}

test "a scalar truncation with the box-overrun detail stays WARN and carries its text" {
	// The scalar-only paths pass libjxlz's detail too: without it, code 2 at
	// WARN would be judged against detail none and turn indeterminate.
	const allocator = std.testing.allocator;
	const raw = JxlReportedFinding{
		.raw_verdict = 0, .raw_code = 2, .raw_severity = 1, .raw_origin = @intFromEnum(JxlOrigin.warn),
		.raw_detail = @intFromEnum(JxlDetail.codestream_box_overrun), .offset = 4, .host_offset = 4, .exact = false,
	};
	const f = try withDetail(allocator, translateJxlFinding(raw, 20, 0), raw.raw_detail);
	defer if (f.detail) |d| allocator.free(d);
	try std.testing.expectEqual(Severity.warn, f.severity);
	try std.testing.expectEqual(FindingCode.jxl_truncated, f.code.?);
	try std.testing.expectEqualStrings("the final codestream box declares more bytes than the input holds, yet its codestream decodes completely", f.detail orelse return error.TestExpectedDetail);
	var without = raw;
	without.raw_detail = @intFromEnum(JxlDetail.none);
	try std.testing.expectEqual(StrictVerdict.indeterminate, mapJxlFindingWithOrigin(0, 2, without.raw_origin.?, without.raw_detail).verdict);
	// An unknown detail adds no text.
	const unknown = try withDetail(allocator, translateJxlFinding(raw, 20, 0), 99);
	try std.testing.expect(unknown.detail == null);
}
