//! ITU-T T.87 Annex E conformance streams and reference images (HP,
//! BSD-3-Clause per CharLS REUSE.toml), staged from the declared charls
//! source input rather than copied into the repository, as the module
//! `jpegls_conformance`. Without charls (cross-target builds) the module
//! says so (`available = false`) and the tests that need it skip.

const std = @import("std");

/// Paths under the charls test/data directory; staged flat.
const names = [_][]const u8{
    "conformance/t8nde0.jls",   "conformance/t8nde3.jls",    "conformance/test8bs2.pgm",
    "conformance/t16e0.jls",    "conformance/t16e3.jls",     "conformance/test16.pgm",
    "conformance/test8.ppm",    "conformance/t8sse0.jls",    "conformance/t8sse3.jls",
    "conformance/t8c0e0.jls",   "conformance/t8c0e3.jls",    "conformance/test8r.pgm",
    "conformance/test8gr4.pgm", "test16_rm_5.jls",           "test8_ilv_none_rm_7.jls",
    "test8_ilv_line_rm_7.jls",  "test8_ilv_sample_rm_7.jls", "test8_ilv_sample_rm_300.jls",
};

/// `charls_src` must be set when `with_charls` is.
pub fn module(b: *std.Build, with_charls: bool, charls_src: ?[]const u8) *std.Build.Module {
    const files = b.addWriteFiles();
    if (with_charls) {
        for (names) |name| _ = files.addCopyFile(
            .{ .cwd_relative = b.fmt("{s}/test/data/{s}", .{ charls_src.?, name }) },
            std.fs.path.basename(name),
        );
        _ = files.add("conformance.zig",
            \\pub const available = true;
            \\pub const t8nde0 = @embedFile("t8nde0.jls");
            \\pub const t8nde3 = @embedFile("t8nde3.jls");
            \\pub const test8bs2 = @embedFile("test8bs2.pgm");
            \\pub const test8r = @embedFile("test8r.pgm");
            \\pub const test8gr4 = @embedFile("test8gr4.pgm");
            \\pub const t16e0 = @embedFile("t16e0.jls");
            \\pub const t16e3 = @embedFile("t16e3.jls");
            \\pub const test16 = @embedFile("test16.pgm");
            \\pub const test8 = @embedFile("test8.ppm");
            \\pub const t8sse0 = @embedFile("t8sse0.jls");
            \\pub const t8c0e0 = @embedFile("t8c0e0.jls");
            \\pub const t8c0e3 = @embedFile("t8c0e3.jls");
            \\pub const t8sse3 = @embedFile("t8sse3.jls");
            \\pub const test16_rm_5 = @embedFile("test16_rm_5.jls");
            \\pub const test8_ilv_none_rm_7 = @embedFile("test8_ilv_none_rm_7.jls");
            \\pub const test8_ilv_line_rm_7 = @embedFile("test8_ilv_line_rm_7.jls");
            \\pub const test8_ilv_sample_rm_7 = @embedFile("test8_ilv_sample_rm_7.jls");
            \\pub const test8_ilv_sample_rm_300 = @embedFile("test8_ilv_sample_rm_300.jls");
            \\
        );
    } else {
        _ = files.add("conformance.zig",
            \\pub const available = false;
            \\pub const t8nde0 = "";
            \\pub const t8nde3 = "";
            \\pub const test8bs2 = "";
            \\pub const test8r = "";
            \\pub const test8gr4 = "";
            \\pub const t16e0 = "";
            \\pub const t16e3 = "";
            \\pub const test16 = "";
            \\pub const test8 = "";
            \\pub const t8sse0 = "";
            \\pub const t8c0e0 = "";
            \\pub const t8c0e3 = "";
            \\pub const t8sse3 = "";
            \\pub const test16_rm_5 = "";
            \\pub const test8_ilv_none_rm_7 = "";
            \\pub const test8_ilv_line_rm_7 = "";
            \\pub const test8_ilv_sample_rm_7 = "";
            \\pub const test8_ilv_sample_rm_300 = "";
            \\
        );
    }
    return b.createModule(.{
        .root_source_file = files.getDirectory().path(b, "conformance.zig"),
    });
}
