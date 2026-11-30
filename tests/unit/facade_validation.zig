const std = @import("std");
const jpegz = @import("jpegz");


// The tests live in these files; importing them here keeps this file the
// build's test root.
test {
    _ = @import("facade_validation_jp2_sof3.zig");
    _ = @import("facade_validation_jfif_classic.zig");
    _ = @import("facade_validation_jxl_mapping.zig");
    _ = @import("facade_validation_jxl_depth.zig");
    _ = @import("facade_validation_identity_decode.zig");
}

test "the jpegz code under test is built in the test optimize mode" {
    // build.zig must import the test twin of the jpegz module here, not the
    // library module, which is ReleaseFast by default. (The options module
    // declares its own copy of the OptimizeMode enum: compare the names.)
    try std.testing.expectEqualStrings(@tagName(@import("jpegz_test_options").optimize), @tagName(jpegz.internal.optimize_mode));
}
