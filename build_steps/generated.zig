//! Generated files: the C ABI's error header (include/jpegz_errno.h, from
//! src/core/errors.zig) next to the curated include/jpegz_core.h, and
//! docs/FINDING_CODES.md (owner, approval basis and introducing commit for
//! every FindingCode, from src/core/finding_provenance.zig).

const std = @import("std");

pub const Generated = struct {
    /// The generated jpegz_errno.h, for C consumers' include paths.
    errno_h: std.Build.LazyPath,
    /// Fails when the committed docs/FINDING_CODES.md is stale.
    check_codes: *std.Build.Step.Run,
    provenance_tests: *std.Build.Step.Compile,
};

pub fn add(b: *std.Build, lib: *std.Build.Step.Compile, test_filters: []const []const u8) Generated {
    const errors_mod = b.createModule(.{
        .root_source_file = b.path("src/core/errors.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseFast,
    });
    const gen_header_mod = b.createModule(.{
        .root_source_file = b.path("tools/gen_c_header.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseFast,
    });
    gen_header_mod.addImport("errors", errors_mod);
    const gen_header_exe = b.addExecutable(.{
        .name = "jpegz-gen-header",
        .root_module = gen_header_mod,
    });
    const run_gen = b.addRunArtifact(gen_header_exe);
    const generated_errno_h = run_gen.addOutputFileArg("jpegz_errno.h");
    lib.step.dependOn(&run_gen.step);

    b.installFile("include/jpegz_core.h", "include/jpegz_core.h");
    const installed_errno = b.addInstallFileWithDir(
        generated_errno_h,
        .header,
        "jpegz_errno.h",
    );
    b.getInstallStep().dependOn(&installed_errno.step);

    // `zig build finding-codes` rewrites docs/FINDING_CODES.md; `zig build
    // test` fails when the committed copy is stale.
    const provenance_mod = b.createModule(.{
        .root_source_file = b.path("src/core/finding_provenance.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const gen_codes_mod = b.createModule(.{
        .root_source_file = b.path("tools/gen_finding_codes.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    gen_codes_mod.addImport("provenance", provenance_mod);
    const gen_codes_exe = b.addExecutable(.{
        .name = "jpegz-gen-finding-codes",
        .root_module = gen_codes_mod,
    });
    const run_gen_codes = b.addRunArtifact(gen_codes_exe);
    const generated_codes_md = run_gen_codes.addOutputFileArg("FINDING_CODES.md");
    const update_codes = b.addUpdateSourceFiles();
    update_codes.addCopyFileToSource(generated_codes_md, "docs/FINDING_CODES.md");
    b.step("finding-codes", "Regenerate docs/FINDING_CODES.md from the provenance table")
        .dependOn(&update_codes.step);
    const check_codes = b.addRunArtifact(gen_codes_exe);
    check_codes.addArg("--check");
    check_codes.addFileArg(b.path("docs/FINDING_CODES.md"));
    const provenance_tests = b.addTest(.{
        .filters = test_filters,
        .name = "finding_provenance",
        .root_module = provenance_mod,
    });
    return .{ .errno_h = generated_errno_h, .check_codes = check_codes, .provenance_tests = provenance_tests };
}
