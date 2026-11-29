//! M1.5 — `jpegz.validate` tests. Walks the bitstream, accumulates
//! Findings, returns a structured ValidationReport. Never fails-fast
//! on structural errors (per the design doc — validate-mode wants the
//! complete picture, not the first failure).

const std = @import("std");
const jpegz = @import("jpegz");


// The tests live in these files; importing them here keeps this file the
// build's test root.
test {
    _ = @import("validate_progressive_entropy.zig");
    _ = @import("validate_entropy_bounds.zig");
    _ = @import("validate_metadata_tables.zig");
    _ = @import("validate_headers_params.zig");
    _ = @import("validate_data_faults.zig");
    _ = @import("validate_walker_rules.zig");
	_ = @import("validate_tolerant_restart.zig");
	_ = @import("validate_marker_resume.zig");
    _ = @import("validate_jp2_totality.zig");
    _ = @import("validate_known_defects.zig");
    _ = @import("validate_dnl_hierarchy.zig");
    _ = @import("validate_oom.zig");
    _ = @import("validate_totality.zig");
    _ = @import("validate_lossless_range.zig");
    _ = @import("validate_idct_range.zig");
    _ = @import("validate_scan_skip.zig");
    _ = @import("validate_tolerant_decode.zig");
    _ = @import("validate_lossless_out_of_range.zig");
}

test "the jpegz code under test is built in the test optimize mode" {
    // build.zig must import the test twin of the jpegz module here, not the
    // library module, which is ReleaseFast by default. (The options module
    // declares its own copy of the OptimizeMode enum: compare the names.)
    try std.testing.expectEqualStrings(@tagName(@import("jpegz_test_options").optimize), @tagName(jpegz.internal.optimize_mode));
}
