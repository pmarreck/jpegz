//! Brotli for libjxlz, which reads Brotli-compressed JXL container
//! metadata (and whose validator exports reach the encoder too). With
//! `-Dbrotli-src=PATH` or BROTLI_SRC, the pinned source is compiled with
//! Zig's clang, as charls is, so every target links the same static Brotli;
//! the flake always passes it. Without it, BROTLI_INCLUDE_DIR /
//! BROTLI_LIB_DIR name system libraries, for consumers that provide their
//! own.

const std = @import("std");

/// How executables and tests get Brotli: compiled from the pinned source,
/// or system libraries in an optional directory.
pub const Link = union(enum) {
    vendored: *std.Build.Step.Compile,
    system: ?[]const u8,
};

pub const Brotli = struct {
    include_dir: ?[]const u8,
    link: Link,
};

/// Read the Brotli options and, for a pinned source, build the library.
pub fn configure(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Brotli {
    const src_path: ?[]const u8 = b.option(
        []const u8,
        "brotli-src",
        "Path to a Brotli source tree (with c/common, c/dec, c/enc, c/include); compiled with Zig",
    ) orelse b.graph.environ_map.get("BROTLI_SRC");
    if (src_path) |src| return .{
        .include_dir = b.fmt("{s}/c/include", .{src}),
        .link = .{ .vendored = vendored(b, src, target, optimize) },
    };
    return .{
        .include_dir = b.graph.environ_map.get("BROTLI_INCLUDE_DIR"),
        .link = .{ .system = b.graph.environ_map.get("BROTLI_LIB_DIR") },
    };
}

pub fn addIncludes(mod: *std.Build.Module, include_dir: ?[]const u8) void {
    if (include_dir) |path| mod.addIncludePath(.{ .cwd_relative = path });
}

pub fn link(mod: *std.Build.Module, how: Link) void {
    switch (how) {
        .vendored => |lib| mod.linkLibrary(lib),
        .system => |lib_dir| {
            if (lib_dir) |path| mod.addLibraryPath(.{ .cwd_relative = path });
            mod.linkSystemLibrary("brotlienc", .{});
            mod.linkSystemLibrary("brotlidec", .{});
            mod.linkSystemLibrary("brotlicommon", .{});
        },
    }
}

/// Brotli's common, decoder and encoder sources (google/brotli c/), as one
/// static library built by Zig for `target`. The list is explicit so that a
/// source bump which adds or drops a file fails here instead of linking a
/// partial library.
fn vendored(
    b: *std.Build,
    src: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    mod.addIncludePath(.{ .cwd_relative = b.fmt("{s}/c/include", .{src}) });
    const flags: []const []const u8 = &.{ "-std=c99", "-Wno-unused-parameter" };
    mod.addCSourceFiles(.{ .root = .{ .cwd_relative = b.fmt("{s}/c/common", .{src}) }, .flags = flags, .files = &.{
        "constants.c", "context.c", "dictionary.c", "platform.c", "shared_dictionary.c", "transform.c",
    } });
    mod.addCSourceFiles(.{ .root = .{ .cwd_relative = b.fmt("{s}/c/dec", .{src}) }, .flags = flags, .files = &.{
        "bit_reader.c", "decode.c", "huffman.c", "prefix.c", "state.c", "static_init.c",
    } });
    mod.addCSourceFiles(.{ .root = .{ .cwd_relative = b.fmt("{s}/c/enc", .{src}) }, .flags = flags, .files = &.{
        "backward_references.c", "backward_references_hq.c",     "bit_cost.c",        "block_splitter.c",
        "brotli_bit_stream.c",   "cluster.c",                    "command.c",         "compound_dictionary.c",
        "compress_fragment.c",   "compress_fragment_two_pass.c", "dictionary_hash.c", "encode.c",
        "encoder_dict.c",        "entropy_encode.c",             "fast_log.c",        "histogram.c",
        "literal_cost.c",        "memory.c",                     "metablock.c",       "static_dict.c",
        "static_dict_lut.c",     "static_init.c",                "utf8_util.c",
    } });
    return b.addLibrary(.{ .name = "brotli", .root_module = mod, .linkage = .static });
}
