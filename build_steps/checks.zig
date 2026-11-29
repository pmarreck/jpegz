//! The rest of the `test` step: the corruption-coverage statistics tool and
//! its driver, and the Bash checks of the repository's scripts.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const Tests = @import("tests.zig").Tests;

pub fn add(c: Ctx, t: Tests) void {
    const b = c.b;
    // Corruption-coverage statistics are std-only. The Bash driver is checked
    // with fakes, so this does not fetch corruption-reader or run a campaign.
    const coverage_mod = b.createModule(.{
        .root_source_file = b.path("tools/coverage_stats.zig"),
        .target = c.target,
        .optimize = c.test_optimize,
    });
    const coverage_tests = c.addTest("coverage_stats", coverage_mod);
    t.test_step.dependOn(&b.addRunArtifact(coverage_tests).step);
    t.test_build_step.dependOn(&coverage_tests.step);
    const coverage_exe = b.addExecutable(.{
        .name = "jpegz-coverage-stats",
        .root_module = coverage_mod,
    });
    const coverage_install = b.addInstallArtifact(coverage_exe, .{});
    b.step("coverage-stats", "Build the corruption-coverage statistics tool").dependOn(&coverage_install.step);
    const coverage_cli = b.addSystemCommand(&.{ "bash", "tests/cli/corruption_coverage.bash" });
    coverage_cli.addFileArg(coverage_exe.getEmittedBin());
    coverage_cli.step.dependOn(&coverage_exe.step);
    t.test_step.dependOn(&coverage_cli.step);

    const scripts = [_][]const u8{
        // Shell entry must not `zig fetch` libjxlz when that pin is already cached.
        "tests/cli/seed_libjxlz_cache.bash",
        "tests/cli/fuzz.bash",
        // A saved crash record must decode to the exact crash bytes.
        "tests/cli/fuzz-save-crash.bash",
        // ./test must not publish Nix result links into the checkout.
        "tests/cli/test-entry.bash",
        // Pre-build sibling-pin freshness gate, against local Git fixtures.
        "tests/cli/dependency-freshness.bash",
    };
    for (scripts) |script| t.test_step.dependOn(&b.addSystemCommand(&.{ "bash", script }).step);
}
