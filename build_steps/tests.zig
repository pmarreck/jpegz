//! The `test` and `test-build` steps and the Zig test suites.
//!
//! FLEET FLOOR: tests run ReleaseSafe (fleet finding 2026-07-01, Pattern 3;
//! tiffz and jp2z enforce the same floor). ReleaseFast masks UB (integer
//! overflow, bounds), so a green suite can hide real crashers: jpegls
//! setDefaultThresholds overflowed on valid 16-bit input invisibly, and in
//! 2026-08 three separate decode-path crashes passed every local run while
//! being silent out-of-bounds reads rather than panics.
//!
//! Enforcement is in build.zig (`test_optimize`, default ReleaseSafe), not
//! only in flake.nix. It used to be flake-only, on the reasoning that a
//! per-module `.optimize` could not reach the inline tests: they root on the
//! shared `jpegz` module, which must stay ReleaseFast for the shipped
//! library. A test twin of that module (same root file, differing only in
//! optimize mode) removes that obstacle.
//!
//! That gap was not academic. `./test` ran the flake check and was safe,
//! but `zig build test` in the devShell silently ran ReleaseFast, so a dev
//! got weaker guarantees than the CI gate they were trying to predict, and
//! the three crashes above are what that cost.
//!
//! The tests/ suites closed it only on 2026-11-29: until then they imported
//! the library module itself, so a local `zig build test` still compiled
//! the decoder and validator they exercise at ReleaseFast (a probe printed
//! "test-root=ReleaseSafe jpegz=ReleaseFast"). Every suite now imports a
//! test twin and checks `jpegz.internal.optimize_mode` against
//! `jpegz_test_options`, so a suite wired to the library module fails.
//!
//! Benchmarks and the packaged library stay ReleaseFast.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const Generated = @import("generated.zig").Generated;
const conformance = @import("conformance.zig");

pub const Tests = struct {
    test_step: *std.Build.Step,
    test_build_step: *std.Build.Step,
    /// The JPEG-LS conformance streams (conformance.zig).
    conformance: *std.Build.Module,
    /// `jpegz_test_options`: the optimize mode the code under test must have.
    options: *std.Build.Module,
};

/// Modules that own their tests, each its own test binary.
const unit_roots = [_]struct { name: []const u8, root: []const u8 }{
    .{ .name = "decode_bitstream", .root = "src/decode/bitstream.zig" },
    .{ .name = "decode_huffman", .root = "src/decode/huffman.zig" },
    .{ .name = "decode_idct", .root = "src/decode/idct.zig" },
    .{ .name = "core_last_error", .root = "src/core/last_error.zig" },
    .{ .name = "decode_arith_coder", .root = "src/decode/arith_coder.zig" },
};

/// `jpegls_bitstream` is the test-mode module build.zig wires into the test
/// twins; its own tests run here.
pub fn add(c: Ctx, gen: Generated, jpegls_bitstream: *std.Build.Module) Tests {
    const b = c.b;
    const test_step = b.step("test", "Run unit tests (ReleaseSafe by default; -Dtest-optimize overrides)");
    const test_build_step = b.step("test-build", "Compile all tests without running, for cross-target link verification");
    test_step.dependOn(&gen.check_codes.step);
    test_step.dependOn(&b.addRunArtifact(gen.provenance_tests).step);
    const test_options = b.addOptions();
    test_options.addOption(std.builtin.OptimizeMode, "optimize", c.test_optimize);
    const t: Tests = .{
        .test_step = test_step,
        .test_build_step = test_build_step,
        .conformance = conformance.module(b, c.with_charls, c.native.charls_src),
        .options = test_options.createModule(),
    };

    // Public smoke suite: imports `jpegz` like any consumer.
    const smoke = suite(c, t, "smoke", "tests/unit/smoke.zig", c.jpegz_test);
    c.linkJpegSystemDeps(smoke.mod);
    test_build_step.dependOn(&smoke.tests.step);

    // Inline tests in the core module itself. Inspecting the provider's
    // enums also emits its C API exports.
    c.linkBrotli(c.jpegz_test);
    const jpegz_inline_tests = c.addTest("jpegz_inline", c.jpegz_test);
    test_step.dependOn(&b.addRunArtifact(jpegz_inline_tests).step);
    test_build_step.dependOn(&jpegz_inline_tests.step);

    for (unit_roots) |u| {
        const mod = b.createModule(.{
            .root_source_file = b.path(u.root),
            .target = c.target,
            .optimize = c.test_optimize,
        });
        const tests = c.addTest(u.name, mod);
        test_step.dependOn(&b.addRunArtifact(tests).step);
        test_build_step.dependOn(&tests.step);
    }
    const jpegls_bitstream_tests = c.addTest("decode_jpegls_bitstream", jpegls_bitstream);
    test_step.dependOn(&b.addRunArtifact(jpegls_bitstream_tests).step);
    test_build_step.dependOn(&jpegls_bitstream_tests.step);

    // Decode suite. The decoder modules (baseline.zig and the rest) are
    // tested through the public API here and in the validate suite; a test
    // root of their own would put their files in two modules.
    const decode = suite(c, t, "decode", "tests/unit/decode.zig", c.jpegz_test);
    c.linkJpegSystemDeps(decode.mod);
    decode.mod.addImport("jpegls_conformance", t.conformance);
    test_build_step.dependOn(&decode.tests.step);

    // Validate suite (the marker walker and the codec checks).
    const validate = suite(c, t, "validate", "tests/unit/validate.zig", c.jpegz_test);
    c.linkJpegSystemDeps(validate.mod);
    test_build_step.dependOn(&validate.tests.step);

    // Honest four-way JPEG 2000 / JPEG XL validation facade. This suite uses
    // the validation-only module, so its link graph cannot inherit the
    // decode/oracle libraries attached to the jpegz module.
    const facade = suite(c, t, "facade_validation", "tests/unit/facade_validation.zig", c.jpegz_validation_test);
    c.linkBrotli(facade.mod);
    b.step("test-facade", "Run the JPEG-family facade validation tests").dependOn(&b.addRunArtifact(facade.tests).step);
    // Native Brotli is intentionally not smuggled into a Windows artifact.
    // A dedicated cross-Brotli facade target can be added once the flake owns
    // the corresponding mingw library; the existing all-tests cross gate must
    // remain honest and green in the meantime.
    if (c.target.result.os.tag != .windows) test_build_step.dependOn(&facade.tests.step);

    // Locale parsing / resolution. Uses the validation-only module because
    // i18n is pure Zig and must never be a reason to link a C library; it also
    // keeps this suite runnable on the Windows cross target, unlike the facade
    // suite.
    const i18n = suite(c, t, "i18n", "tests/unit/i18n.zig", c.jpegz_validation_test);
    if (c.target.result.os.tag != .windows) test_build_step.dependOn(&i18n.tests.step);

    // JPEG 2000 decode suite (the openjpeg wrapper).
    const decode_jp2 = suite(c, t, "decode_jp2", "tests/unit/decode_jp2.zig", c.jpegz_test);
    c.linkJpegSystemDeps(decode_jp2.mod);
    test_build_step.dependOn(&decode_jp2.tests.step);
    return t;
}

const Suite = struct { mod: *std.Build.Module, tests: *std.Build.Step.Compile };

/// A test suite rooted at `root`, importing `jpegz` (a test twin) and the
/// optimize mode it must have; it runs under `test`.
fn suite(c: Ctx, t: Tests, name: []const u8, root: []const u8, jpegz: *std.Build.Module) Suite {
    const mod = c.b.createModule(.{
        .root_source_file = c.b.path(root),
        .target = c.target,
        .optimize = c.test_optimize,
    });
    mod.addImport("jpegz", jpegz);
    mod.addImport("jpegz_test_options", t.options);
    const tests = c.addTest(name, mod);
    t.test_step.dependOn(&c.b.addRunArtifact(tests).step);
    return .{ .mod = mod, .tests = tests };
}
