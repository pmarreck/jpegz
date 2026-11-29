//! Analysis tools whose sources live in scratch/ (git-ignored): each gets a
//! step when its file is present, so a fresh checkout builds without them.
//! They consume jpegz's public and test surface (`jpegz.internal`), so the
//! jpegz module covers everything they need.

const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;

const Tool = struct { source: []const u8, name: []const u8, description: []const u8 };

const tools = [_]Tool{
    .{ .source = "scratch/cleanroom_diff.zig", .name = "cleanroom-diff", .description = "Build the scratch/ cleanroom-diff harness" },
    .{ .source = "scratch/diag_one.zig", .name = "diag-one", .description = "Single-file decoder diagnostic (scratch/diag_one.zig)" },
    .{ .source = "scratch/pixel_diff.zig", .name = "pixel-diff", .description = "Per-pixel cleanroom-vs-wrapper diff (scratch/pixel_diff.zig)" },
    .{ .source = "scratch/dump_coefs_jpegz.zig", .name = "dump-coefs-jpegz", .description = "Dump progressive cleanroom natural-order coefs (scratch/dump_coefs_jpegz.zig)" },
    .{ .source = "scratch/bench_one.zig", .name = "bench-one", .description = "Single-file decode timing harness (scratch/bench_one.zig)" },
};

pub fn add(c: Ctx) void {
    const b = c.b;
    for (tools) |t| {
        std.Io.Dir.cwd().access(b.graph.io, t.source, .{}) catch continue;
        const mod = b.createModule(.{
            .root_source_file = b.path(t.source),
            .target = c.target,
            .optimize = c.optimize,
        });
        mod.addImport("jpegz", c.jpegz);
        c.linkJpegSystemDeps(mod);
        const exe = b.addExecutable(.{ .name = t.name, .root_module = mod });
        b.step(t.name, t.description).dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
}
