//! The C ABI's consumers: the C FFI smoke test (include/jpegz_core.h from a
//! tiny C program linked against libjpegz.a), the `jpegz` C CLI and its
//! black-box suite, and the validation-only closure proof executable.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const Tests = @import("tests.zig").Tests;

pub const Libraries = struct {
    /// The full archive, and the validation-only one.
    full: *std.Build.Step.Compile,
    validation: *std.Build.Step.Compile,
    errno_h: std.Build.LazyPath,
};

pub fn add(c: Ctx, t: Tests, libs: Libraries) void {
    cSmoke(c, t, libs);
    cli(c, t, libs);
    validatorProof(c);
}

/// The same executable dogfoods the public ABI the way validate and tiffz
/// will.
fn cSmoke(c: Ctx, t: Tests, libs: Libraries) void {
    const b = c.b;
    const mod = b.createModule(.{
        .target = c.target,
        .optimize = c.test_optimize,
        .link_libc = true,
    });
    // The c_smoke executable transitively pulls in libjpeg + openjp2
    // because libjpegz.a uses them. When cross-targeting (musl on
    // Linux), Zig's host NIX_LDFLAGS doesn't apply: we have to point
    // c_smoke at the same -Dlibjpeg-lib / -Dopenjpeg-lib paths the
    // library itself was given. Native builds: these options are
    // unset and Zig finds the libs via the host wrapper-cc.
    if (c.with_libjpeg_oracle) mod.linkSystemLibrary("jpeg", .{});
    if (c.with_jp2_decode and c.native.openjpeg_lib != null) mod.linkSystemLibrary("openjp2", .{});
    mod.link_libcpp = true; // libjpegz.a pulls in vendored charls (C++)
    // The full archive now also carries the validation half, whose JXL leg
    // reaches libjxlz's Brotli calls for container metadata. This suite is the
    // one place that exercises BOTH ABI halves against one library, so it is
    // the gate that would catch the two archives' symbol sets diverging.
    c.linkBrotli(mod);
    if (c.native.libjpeg_lib) |p| mod.addLibraryPath(.{ .cwd_relative = p });
    if (c.native.openjpeg_lib) |p| mod.addLibraryPath(.{ .cwd_relative = p });
    const exe = b.addExecutable(.{
        .name = "c_smoke",
        .root_module = mod,
    });
    mod.addCSourceFile(.{
        .file = b.path("tests/cli/smoke.c"),
        .flags = &.{ "-std=c23", "-Wall", "-Wextra", "-Wpedantic" },
    });
    mod.addIncludePath(b.path("include"));
    mod.addIncludePath(libs.errno_h.dirname());
    // C23 #embed needs to reach ../unit/fixtures/ relative to the .c file.
    mod.addIncludePath(b.path("tests"));
    // The FULL archive only: it is the superset, and the two archives are
    // alternatives rather than companions (see src/lib_root.zig: each carries
    // its own last-error slot). This suite exercising both ABI halves against
    // one library is what proves that superset relationship holds.
    mod.linkLibrary(libs.full);
    t.test_step.dependOn(&b.addRunArtifact(exe).step);
    t.test_build_step.dependOn(&exe.step);
}

/// `jpegz` C CLI: the dogfooding consumer of include/jpegz_core.h.
///
/// Written in C on purpose: C cannot `@import` the Zig module, so
/// bypassing the FFI is inexpressible here rather than merely
/// forbidden. Scope is validation only (U5).
fn cli(c: Ctx, t: Tests, libs: Libraries) void {
    const b = c.b;
    const mod = b.createModule(.{
        .target = c.target,
        .optimize = c.optimize,
        .link_libc = true,
    });
    // The CLI is validation-only by design, so it links the validation-only
    // archive: no libjpeg, no openjpeg, no CharLS, no libc++. Brotli is the
    // one C dependency it keeps, because libjxlz reads Brotli-compressed JXL
    // container metadata. Linking the full archive here instead would drag in
    // the nested system archives that LLD refuses and Zig then fails on.
    c.linkBrotli(mod);
    mod.addCSourceFile(.{
        .file = b.path("src/cli/jpegz.c"),
        // Zig leaves NDEBUG undefined in ReleaseSafe, so the debug banner keys
        // on the actual optimize mode instead.
        .flags = &.{ "-std=c23", "-Wall", "-Wextra", "-Wpedantic", if (c.optimize == .Debug) "-DJPEGZ_DEBUG_BUILD=1" else "-DJPEGZ_DEBUG_BUILD=0" },
    });
    mod.addIncludePath(b.path("include"));
    mod.addIncludePath(libs.errno_h.dirname());
    mod.linkLibrary(libs.validation);

    const exe = b.addExecutable(.{
        .name = "jpegz",
        .root_module = mod,
    });
    b.installArtifact(exe);
    t.test_build_step.dependOn(&exe.step);

    // The CLI surface suite is Bash-driven (argument discipline, exit codes,
    // stdin, spaced paths, ANSI suppression): things only reachable by
    // running the built binary as a black box.
    const cli_tests = b.addSystemCommand(&.{ "bash", "tests/cli/validate_cli.bash" });
    cli_tests.addFileArg(exe.getEmittedBin());
    cli_tests.addArg(@tagName(c.optimize));
    cli_tests.step.dependOn(&exe.step);
    t.test_step.dependOn(&cli_tests.step);
}

/// A runnable production-shaped proof artifact. Its root imports only the
/// validation module, which has no decode/oracle library edges. Nix checks
/// its symbols and complete store closure for forbidden JPEG validators.
fn validatorProof(c: Ctx) void {
    const b = c.b;
    const mod = b.createModule(.{
        .root_source_file = b.path("tools/facade_validator_probe.zig"),
        .target = c.target,
        .optimize = c.optimize,
    });
    mod.addImport("jpegz", c.jpegz_validation);
    mod.addAnonymousImport("jp2_fixture", .{
        .root_source_file = b.path("tests/unit/fixtures/jp2_8x8_rgb.jp2"),
    });
    mod.addAnonymousImport("jxl_fixture", .{
        .root_source_file = b.path("tests/unit/fixtures/jxl_delta_palette_valid.jxl"),
    });
    c.linkBrotli(mod);
    const exe = b.addExecutable(.{
        .name = "jpegz-validator-proof",
        .root_module = mod,
    });
    b.step("install-validator", "Install the validation-only closure proof executable")
        .dependOn(&b.addInstallArtifact(exe, .{}).step);
}
