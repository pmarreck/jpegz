//! M1.3 — baseline + progressive wrap (libjpeg-turbo).
//!
//! TDD-red marker: these tests fail today because `jpegz.decode` returns
//! `error.NotImplemented`. They go green when the libjpeg-turbo wrapper
//! lands in `src/ffi/libjpeg_wrapper.zig`.

const std = @import("std");
const jpegz = @import("jpegz");


// The tests live in these files; importing them here keeps this file the
// build's test root.
test {
    _ = @import("decode_basics.zig");
    _ = @import("decode_early_parity.zig");
    _ = @import("decode_jpegls_faults.zig");
    _ = @import("decode_jpegls_tolerant.zig");
    _ = @import("decode_jpegls_maxval.zig");
    _ = @import("validate_jpegls_scan_header.zig");
    _ = @import("decode_arith_12bit.zig");
    _ = @import("decode_lossless.zig");
    _ = @import("decode_lenient_findings.zig");
    _ = @import("decode_tolerant_entropy.zig");
    _ = @import("decode_table_damage.zig");
    _ = @import("decode_table_damage_scan_end.zig");
    _ = @import("decode_tableless_scan.zig");
    _ = @import("decode_arith_tolerant_markers.zig");
    _ = @import("decode_tolerant_scan_end.zig");
    _ = @import("decode_tolerant_lossless.zig");
    _ = @import("decode_arith_tolerant.zig");
    _ = @import("decode_public_findings.zig");
    _ = @import("decode_public_options_misc.zig");
    _ = @import("decode_jpegls_dnl_mapping.zig");
}

test "the jpegz code under test is built in the test optimize mode" {
    // build.zig must import the test twin of the jpegz module here, not the
    // library module, which is ReleaseFast by default. (The options module
    // declares its own copy of the OptimizeMode enum: compare the names.)
    try std.testing.expectEqualStrings(@tagName(@import("jpegz_test_options").optimize), @tagName(jpegz.internal.optimize_mode));
}
