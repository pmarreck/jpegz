//! The C libraries behind jpegz's decode paths and oracles:
//!   - libjpeg-turbo (jpeglib.h, src/ffi/libjpeg_wrapper.zig): the dev/test
//!     oracle only, gated on -Dwith-libjpeg-oracle.
//!   - openjpeg (openjpeg.h, src/ffi/openjpeg_wrapper.zig): jpeg2000.decode,
//!     gated on -Dwith-jp2-decode.
//!   - charls (charls/charls.h, src/ffi/charls_wrapper.zig): vendored,
//!     compiled from source via -Dcharls-src or CHARLS_SRC, gated on
//!     -Dwith-charls.
//! libjpeg and openjpeg are deliberately NOT linked onto the jpegz modules:
//! the modules get their HEADERS, and each consuming artifact links the
//! libraries itself (`linkJpegSystemDeps`).

const std = @import("std");

/// The library directories each consuming artifact links from, and the
/// charls source tree (the JPEG-LS conformance fixtures are staged from it).
pub const Native = struct {
    libjpeg_lib: ?[]const u8,
    openjpeg_lib: ?[]const u8,
    charls_src: ?[]const u8,
};

/// Configure `mods` (the jpegz module and its test twin) for the C
/// libraries, and build charls and, when cross-compiling, openjpeg.
pub fn attach(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    mods: []const *std.Build.Module,
    with_charls: bool,
    with_jp2_decode: bool,
) Native {
    if (with_charls) {
        for (mods) |m| m.link_libcpp = true;
    }
    for (mods) |m| m.link_libc = true;

    // Optional explicit include / library paths from the flake. When
    // cross-targeting (musl on Linux), Zig's host NIX_CFLAGS / NIX_LDFLAGS
    // don't apply; the flake passes the right pkgsStatic paths via these
    // -D options. On native builds these are unset and Zig finds the
    // libraries via the host wrapper-cc as usual.
    const opt_libjpeg_inc = b.option([]const u8, "libjpeg-include", "Path to libjpeg headers");
    const opt_libjpeg_lib = b.option([]const u8, "libjpeg-lib", "Path to libjpeg library directory");
    const opt_openjpeg_inc = b.option([]const u8, "openjpeg-include", "Path to openjpeg headers (incl. version subdir)");
    const opt_openjpeg_lib = b.option([]const u8, "openjpeg-lib", "Path to openjpeg library directory");
    if (opt_libjpeg_inc) |p| for (mods) |m| m.addIncludePath(.{ .cwd_relative = p });
    if (opt_libjpeg_lib) |p| for (mods) |m| m.addLibraryPath(.{ .cwd_relative = p });
    if (opt_openjpeg_inc) |p| for (mods) |m| m.addIncludePath(.{ .cwd_relative = p });
    if (opt_openjpeg_lib) |p| for (mods) |m| m.addLibraryPath(.{ .cwd_relative = p });

    // openjpeg linkage: link the system lib when a path is provided (native
    // nix build: the flake passes -Dopenjpeg-lib); otherwise Zig-vendor it
    // from deps/openjpeg (a self-contained no-SIMD libopenjp2) so jpegz
    // cross-compiles to every target including windows-{x86_64,aarch64}.
    if (!with_jp2_decode) {
        // -Dwith-jp2-decode=false: no OpenJPEG edge of any kind. The wrapper's
        // @cImport is pruned too, so neither the header nor the library is
        // needed. Strict JP2 validation (jp2z) is unaffected.
    } else if (opt_openjpeg_lib != null) {
        // Linked per-artifact by linkJpegSystemDeps, not here.
    } else if (b.lazyDependency("openjpeg", .{ .target = target, .optimize = optimize })) |openjpeg_dep| {
        // lazyDependency (not dependency): the vendored openjp2 source is
        // fetched ONLY when this branch runs (cross-compile, no system lib).
        // The native system-openjpeg path above never calls this, so the
        // sandboxed Linux build never needs network for openjpeg_src.
        for (mods) |m| m.linkLibrary(openjpeg_dep.artifact("openjp2"));
    }

    // charls: vendored, compiled by Zig (gated on -Dwith-charls).
    //
    // We tried two paths through nixpkgs binaries first; both broke
    // (gcc/libstdc++ vs Zig's libc++ symbol mismatch on Linux musl,
    // then libcxxStdenv-on-musl missing libgcc_eh). Vendoring the
    // source and compiling via Zig's own clang+libc++ keeps the C++
    // stdlib consistent end-to-end. The resulting `libcharls.a`
    // ships with us.
    //
    // Source path comes from `-Dcharls-src=...` (set by flake) or
    // `CHARLS_SRC` env var (set by dev shell).
    const charls_src_path: ?[]const u8 = b.option(
        []const u8,
        "charls-src",
        "Path to vendored charls source tree (with src/ + include/charls/)",
    ) orelse b.graph.environ_map.get("CHARLS_SRC");
    if (with_charls) {
        const path = charls_src_path orelse @panic(
            "charls source path required: pass -Dcharls-src=PATH or set CHARLS_SRC env. " ++
                "Inside the nix devShell or nix build, both are configured automatically. " ++
                "Consumers that don't need JPEG-LS can pass -Dwith-charls=false.",
        );
        const charls_lib = charls(b, target, optimize, path);
        for (mods) |m| m.linkLibrary(charls_lib);
        for (mods) |m| m.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{path}) });
    }
    return .{ .libjpeg_lib = opt_libjpeg_lib, .openjpeg_lib = opt_openjpeg_lib, .charls_src = charls_src_path };
}

/// Attach libjpeg / openjpeg to a CONSUMING ARTIFACT rather than to the
/// shared jpegz module.
///
/// Linking a system STATIC library onto a module whose graph produces a
/// static library makes Zig bundle that `.a` as a member of the output
/// `.a`. LLD cannot use an archive nested inside an archive: it warns
/// ("neither ET_REL nor LLVM bitcode") and Zig escalates that warning to a
/// hard error the moment a link needs a symbol that makes it try to load
/// the member. The result is a `libjpegz.a` that grows more unlinkable the
/// more of it a consumer actually uses: adding the JPEG XL leg tripped it,
/// and merely adding the locale exports tripped it again after a green
/// build. Every consumer already links these libraries itself, so the
/// bundled copies were never load-bearing, only hazardous.
///
/// Headers stay on the jpegz module (the @cImports need them to COMPILE);
/// only the link step moves.
pub fn linkJpegSystemDeps(mod: *std.Build.Module, n: Native, oracle: bool, jp2_decode: bool) void {
    if (n.libjpeg_lib) |p| mod.addLibraryPath(.{ .cwd_relative = p });
    if (oracle) mod.linkSystemLibrary("jpeg", .{});
    if (!jp2_decode) return; // -Dwith-jp2-decode=false: no openjp2 edge
    if (n.openjpeg_lib) |p| mod.addLibraryPath(.{ .cwd_relative = p });
    if (n.openjpeg_lib != null) mod.linkSystemLibrary("openjp2", .{});
}

fn charls(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, path: []const u8) *std.Build.Step.Compile {
    const charls_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    charls_mod.link_libcpp = true;
    charls_mod.addCSourceFiles(.{
        .root = .{ .cwd_relative = path },
        .files = &.{
            "src/charls_jpegls_decoder.cpp",
            "src/charls_jpegls_encoder.cpp",
            "src/golomb_lut.cpp",
            "src/jpeg_stream_reader.cpp",
            "src/jpeg_stream_writer.cpp",
            "src/jpegls_error.cpp",
            "src/make_scan_codec.cpp",
            "src/quantization_lut.cpp",
            "src/validate_spiff_header.cpp",
            "src/version.cpp",
        },
        .flags = &.{
            "-std=c++17",
            "-fexceptions",
            "-Wno-unused-parameter",
        },
    });
    charls_mod.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{path}) });
    charls_mod.addIncludePath(.{ .cwd_relative = b.fmt("{s}/src", .{path}) });
    return b.addLibrary(.{
        .name = "charls",
        .linkage = .static,
        .root_module = charls_mod,
    });
}
