const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // ReleaseFast default — see CLAUDE.md "Zig-Specific Notes"
    const optimize_explicit = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Optimization mode (default: ReleaseFast)",
    );
    const optimize = optimize_explicit orelse .ReleaseFast;

    // TESTS default to ReleaseSafe, builds to ReleaseFast (Peter, 2026-08-14:
    // "correctness first, worry about speed later").
    //
    // ReleaseFast compiles out index-bounds and integer-cast checks, so a test
    // suite running under it cannot observe a whole class of defect. Three
    // real crashes in the JPEG decode path were passing every local
    // `zig build test` for exactly this reason — under ReleaseFast they were
    // not panics at all, but silent out-of-bounds reads and UB, which is
    // strictly worse. They only appeared once safety checks were on.
    //
    // The Nix `test` check already passed -Doptimize=ReleaseSafe, so CI was
    // right and the devShell was the gap: a dev running `zig build test`
    // locally got weaker guarantees than the gate they were trying to
    // predict. This closes that.
    //
    // An explicit -Doptimize still wins, so `-Doptimize=Debug` debugs
    // everything. Benchmarks must stay ReleaseFast and set it themselves.
    const test_optimize = b.option(
        std.builtin.OptimizeMode,
        "test-optimize",
        "Optimization mode for TEST artifacts (default: ReleaseSafe — safety checks catch UB that ReleaseFast compiles out)",
    ) orelse optimize_explicit orelse .ReleaseSafe;

    // ============================================================
    // Core Zig library: src/jpegz.zig
    // No I/O — pure decode logic. The C FFI (Phase 1 milestone 6)
    // and any consumer (validate, tiffz) will sit on top of this.
    // ============================================================
    const jpegz_mod = b.addModule("jpegz", .{
        .root_source_file = b.path("src/jpegz.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Brotli (libjxlz reads Brotli-compressed JXL container metadata and its
    // validator exports reach the encoder too). With `-Dbrotli-src=PATH` or
    // BROTLI_SRC, the pinned source is compiled here with Zig's clang, as
    // charls is, so every target links the same static Brotli; the flake
    // always passes it. Without it, BROTLI_INCLUDE_DIR / BROTLI_LIB_DIR name
    // system libraries, for consumers that provide their own.
    const brotli_src_path: ?[]const u8 = b.option(
        []const u8,
        "brotli-src",
        "Path to a Brotli source tree (with c/common, c/dec, c/enc, c/include); compiled with Zig",
    ) orelse b.graph.environ_map.get("BROTLI_SRC");
    const brotli_include_dir: ?[]const u8 = if (brotli_src_path) |src|
        b.fmt("{s}/c/include", .{src})
    else
        b.graph.environ_map.get("BROTLI_INCLUDE_DIR");
    const brotli_link: BrotliLink = if (brotli_src_path) |src| .{ .vendored = vendoredBrotli(b, src, target, optimize) } else .{
        .system = b.graph.environ_map.get("BROTLI_LIB_DIR"),
    };

    const addBrotliIncludes = struct {
        fn apply(mod: *std.Build.Module, include_dir: ?[]const u8) void {
            if (include_dir) |path| mod.addIncludePath(.{ .cwd_relative = path });
        }
    }.apply;
    const linkBrotli = struct {
        fn apply(mod: *std.Build.Module, link: BrotliLink) void {
            switch (link) {
                .vendored => |lib| mod.linkLibrary(lib),
                .system => |lib_dir| {
                    if (lib_dir) |path| mod.addLibraryPath(.{ .cwd_relative = path });
                    mod.linkSystemLibrary("brotlienc", .{});
                    mod.linkSystemLibrary("brotlidec", .{});
                    mod.linkSystemLibrary("brotlicommon", .{});
                },
            }
        }
    }.apply;

    // -Dwith-charls=false lets consumers that don't need JPEG-LS
    // (e.g. tiffz, which only needs baseline/progressive/lossless
    // for Compression=7 and DNG raw) skip the charls compile + link
    // entirely. Default true so jpegz's own CI keeps full coverage.
    const with_charls = b.option(
        bool,
        "with-charls",
        "Compile + link vendored charls (JPEG-LS support). Default true.",
    ) orelse true;

    // -Dwith-libjpeg-oracle=false drops libjpeg-turbo from the build. It is
    // ONLY used as the byte-perfect test oracle (jpegz.internal.wrapperDecode /
    // wrapperDumpCoefs); the runtime decode() path is cleanroom-only and never
    // calls it. Default true so jpegz CI + oracle comparisons keep working;
    // prod / consumer builds pass false to shed the libjpeg-turbo dependency.
    const with_libjpeg_oracle = b.option(
        bool,
        "with-libjpeg-oracle",
        "Compile + link libjpeg-turbo as the dev/test oracle. Default true; false drops it from prod.",
    ) orelse true;

    // -Dwith-jxl=false drops the JPEG XL leg of the validation facade.
    //
    // It is for consumers that do not want Brotli at all: libjxlz reads
    // Brotli-compressed JXL container metadata through
    // `@cImport(<brotli/decode.h>)`. A JXL file on a build without this leg
    // validates as `indeterminate` with `jxl_validator_unavailable`; sniffing
    // still identifies the format. Windows used to need it, since nixpkgs has
    // no mingw-w64 Brotli Zig can link; Brotli is now compiled from pinned
    // source (`-Dbrotli-src`, below), so every target can carry JXL.
    const with_jxl = b.option(
        bool,
        "with-jxl",
        "Compile + link the JPEG XL validation leg (needs Brotli). Default true.",
    ) orelse true;

    // -Dwith-jp2-decode=false drops OpenJPEG entirely: the wrapper's @cImport
    // never runs and no openjp2 link edge is created.
    //
    // Requested by validate (2026-08-11) for their v1 production closure,
    // whose rule is no non-first-party codecs. `jpeg2000.decode` is the ONLY
    // path that touches OpenJPEG; strict JP2 validation is jp2z and stays
    // fully functional with this off, which is the point — a consumer that
    // validates but never decodes JP2 should not carry a JPEG 2000 codec.
    //
    // With it off, `jpeg2000.decode` returns error.NotImplemented rather than
    // failing to compile, so the shape of the API does not change per build.
    const with_jp2_decode = b.option(
        bool,
        "with-jp2-decode",
        "Compile + link OpenJPEG for jpeg2000.decode. Default true; false leaves strict JP2 validation intact.",
    ) orelse true;

    // Expose options to Zig source via @import("jpegz_build_options").
    // charls_wrapper.zig branches its @cImport on with_charls, and src/jpegz.zig
    // gates its libjpeg-oracle internals on with_libjpeg_oracle, so neither C
    // header needs to resolve when its gate is off.
    //
    // Name is intentionally namespaced (NOT the conventional `build_options`)
    // to avoid Zig 0.16's package-graph dedup collision when a downstream
    // consumer pulls in two jpegz versions transitively (e.g. validate pins
    // jpegz directly AND through tiffz). Both copies would otherwise register a
    // module called `build_options` and Zig surfaces "file exists in modules
    // build_options1 and build_options3" errors. The jpegz-prefixed name keeps
    // each copy's options module distinct.
    const build_options = b.addOptions();
    build_options.addOption(bool, "with_charls", with_charls);
    build_options.addOption(bool, "with_libjpeg_oracle", with_libjpeg_oracle);
    build_options.addOption(bool, "with_jxl", with_jxl);
    build_options.addOption(bool, "with_jp2_decode", with_jp2_decode);
    const build_options_mod = build_options.createModule();
    // A second module over the SAME root file, differing only in optimize
    // mode, so every test suite (the inline tests, which root on the module
    // itself, and each tests/ suite, which imports it as `jpegz`) runs the
    // code under test at ReleaseSafe while the shipped library stays
    // ReleaseFast. Precedent: `jpegz_validation_mod` below is a third
    // module over this same root.
    //
    // Every configuration call from here on is applied over `jpegz_mods`
    // rather than to `jpegz_mod` directly. That is the point: configuring one
    // and forgetting the other would give the inline tests a subtly different
    // build than the library they are testing, and the difference would be
    // invisible until something failed only in one of them.
    const jpegz_test_mod = b.createModule(.{
        .root_source_file = b.path("src/jpegz.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    const jpegz_mods = [_]*std.Build.Module{ jpegz_mod, jpegz_test_mod };

    for (jpegz_mods) |m| m.addImport("jpegz_build_options", build_options_mod);

    // jp2z supplies the cleanroom T.800 codestream walker behind
    // `jpegz.jpeg2000.validate`. Consumed as a plain Zig module, never
    // through jp2z's C ABI, per Peter's 2026-07-31 facade ruling: routing
    // sibling-Zig calls through a C round-trip sacrifices type safety and
    // comptime for ceremony, and jpegz is the outward-facing C surface for
    // the whole family.
    //
    // Eager (`dependency`, not `lazyDependency`) because jpeg2000.validate
    // always needs it — a lazy dep would force every call site to handle a
    // missing module. Safe in the sandboxed Nix build because the zigDeps
    // fixed-output derivation pre-fetches the entire tree with
    // `zig build --fetch=all`, and all three build phases seed
    // ZIG_GLOBAL_CACHE_DIR from it.
    //
    // We reference ONLY jp2z's public validate/deepValidate functions. Its
    // decode path still routes to OpenJPEG, and Zig's lazy analysis keeps
    // that C dependency off the validation graph. The Nix validator-closure
    // check fails if it ever creeps back on.
    const jp2z_dep = b.dependency("jp2z", .{ .target = target, .optimize = optimize });
    for (jpegz_mods) |m| m.addImport("jp2z", jp2z_dep.module("jp2z"));
    const libjxlz_dep = b.dependency("libjxlz", .{ .target = target, .optimize = optimize });
    const libjxlz_mod = b.createModule(.{
        .root_source_file = libjxlz_dep.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addBrotliIncludes(libjxlz_mod, brotli_include_dir);
    for (jpegz_mods) |m| m.addImport("libjxlz", libjxlz_mod);

    // A separately rooted facade module makes the production validation graph
    // mechanically incapable of inheriting jpegz's libjpeg/OpenJPEG/CharLS
    // decode links. Brotli remains because libjxlz reads Brotli-compressed JXL
    // container metadata; it is not an external JPEG-family validator.
    const validation_build_options = b.addOptions();
    validation_build_options.addOption(bool, "with_charls", false);
    validation_build_options.addOption(bool, "with_libjpeg_oracle", false);
    validation_build_options.addOption(bool, "with_jxl", with_jxl);
    // The validation graph never decodes JP2 — jp2z does the strict walk — so
    // this is false regardless of the flag, making the exclusion explicit
    // rather than relying on lazy analysis to keep OpenJPEG out.
    validation_build_options.addOption(bool, "with_jp2_decode", false);
    const jpegz_validation_mod = b.createModule(.{
        .root_source_file = b.path("src/jpegz.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // Its twin at the test optimize mode, for the suites that test it, as
    // `jpegz_test_mod` is `jpegz_mod`'s; configured over both alike.
    const jpegz_validation_test_mod = b.createModule(.{
        .root_source_file = b.path("src/jpegz.zig"),
        .target = target,
        .optimize = test_optimize,
        .link_libc = true,
    });
    const jpegz_validation_mods = [_]*std.Build.Module{ jpegz_validation_mod, jpegz_validation_test_mod };
    const validation_build_options_mod = validation_build_options.createModule();
    for (jpegz_validation_mods) |m| {
        m.addImport("jpegz_build_options", validation_build_options_mod);
        m.addImport("jp2z", jp2z_dep.module("jp2z"));
        m.addImport("libjxlz", libjxlz_mod);
    }
    // Link C deps (system; provided by Nix flake's buildInputs):
    //   - libjpeg-turbo (jpeglib.h, used by src/ffi/libjpeg_wrapper.zig)
    //                   — DEV/TEST ORACLE ONLY, gated on -Dwith-libjpeg-oracle.
    //   - openjpeg     (openjpeg.h, used by src/ffi/openjpeg_wrapper.zig)
    //   - charls       (charls/charls.h, used by src/ffi/charls_wrapper.zig)
    //                   — VENDORED: compiled from source via -Dcharls-src
    //                   or CHARLS_SRC env, see the charls block below.
    // NOTE: libjpeg and openjpeg are deliberately NOT linked onto `jpegz_mod`.
    // See `linkJpegSystemDeps` below — the shared module supplies HEADERS, and
    // each consuming artifact does its own linking.
    if (with_charls) {
        for (jpegz_mods) |m| m.link_libcpp = true;
    }
    for (jpegz_mods) |m| m.link_libc = true;

    // Optional explicit include / library paths from the flake. When
    // cross-targeting (musl on Linux), Zig's host NIX_CFLAGS / NIX_LDFLAGS
    // don't apply; the flake passes the right pkgsStatic paths via these
    // -D options. On native builds these are unset and Zig finds the
    // libraries via the host wrapper-cc as usual.
    const opt_libjpeg_inc = b.option([]const u8, "libjpeg-include", "Path to libjpeg headers");
    const opt_libjpeg_lib = b.option([]const u8, "libjpeg-lib", "Path to libjpeg library directory");
    const opt_openjpeg_inc = b.option([]const u8, "openjpeg-include", "Path to openjpeg headers (incl. version subdir)");
    const opt_openjpeg_lib = b.option([]const u8, "openjpeg-lib", "Path to openjpeg library directory");
    if (opt_libjpeg_inc) |p| for (jpegz_mods) |m| m.addIncludePath(.{ .cwd_relative = p });
    if (opt_libjpeg_lib) |p| for (jpegz_mods) |m| m.addLibraryPath(.{ .cwd_relative = p });
    if (opt_openjpeg_inc) |p| for (jpegz_mods) |m| m.addIncludePath(.{ .cwd_relative = p });
    if (opt_openjpeg_lib) |p| for (jpegz_mods) |m| m.addLibraryPath(.{ .cwd_relative = p });

    // openjpeg linkage: link the system lib when a path is provided (native
    // nix build — the flake passes -Dopenjpeg-lib); otherwise Zig-vendor it
    // from deps/openjpeg (a self-contained no-SIMD libopenjp2) so jpegz
    // cross-compiles to every target including windows-{x86_64,aarch64}.
    // Attach libjpeg / openjpeg to a CONSUMING ARTIFACT rather than to the
    // shared `jpegz_mod`.
    //
    // Linking a system STATIC library onto a module whose graph produces a
    // static library makes Zig bundle that `.a` as a member of the output
    // `.a`. LLD cannot use an archive nested inside an archive — it warns
    // ("neither ET_REL nor LLVM bitcode") and Zig escalates that warning to a
    // hard error the moment a link needs a symbol that makes it try to load
    // the member. The result is a `libjpegz.a` that grows more unlinkable the
    // more of it a consumer actually uses: adding the JPEG XL leg tripped it,
    // and merely adding the locale exports tripped it again after a green
    // build. Every consumer already links these libraries itself, so the
    // bundled copies were never load-bearing — only hazardous.
    //
    // Headers stay on `jpegz_mod` (the @cImports need them to COMPILE); only
    // the link step moves.
    const linkJpegSystemDeps = struct {
        fn apply(
            mod: *std.Build.Module,
            oracle: bool,
            jp2_decode: bool,
            jpeg_lib: ?[]const u8,
            openjpeg_lib: ?[]const u8,
        ) void {
            if (jpeg_lib) |p| mod.addLibraryPath(.{ .cwd_relative = p });
            if (oracle) mod.linkSystemLibrary("jpeg", .{});
            if (!jp2_decode) return; // -Dwith-jp2-decode=false: no openjp2 edge
            if (openjpeg_lib) |p| mod.addLibraryPath(.{ .cwd_relative = p });
            if (openjpeg_lib != null) mod.linkSystemLibrary("openjp2", .{});
        }
    }.apply;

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
        for (jpegz_mods) |m| m.linkLibrary(openjpeg_dep.artifact("openjp2"));
    }

    // ── charls — vendored, compiled by Zig (gated on -Dwith-charls) ──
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
        const charls_lib = b.addLibrary(.{
            .name = "charls",
            .linkage = .static,
            .root_module = charls_mod,
        });
        for (jpegz_mods) |m| m.linkLibrary(charls_lib);
        for (jpegz_mods) |m| m.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{path}) });
    }

    // The static library is rooted at src/lib_root.zig, NOT src/jpegz.zig.
    // lib_root's only job is to reference `jpegz.c_abi_force_link`, which
    // pulls the C ABI's `export fn`s past dead-code elimination. Keeping that
    // reference out of the importable module root is what lets a pure-Zig
    // consumer (tiffz / validate) import `jpegz` and call `validate()` without
    // openjpeg headers in scope — see src/lib_root.zig for the full rationale,
    // and tests/cli/no_c_consumer.bash for the gate that keeps it true.
    const lib_root_mod = b.createModule(.{
        .root_source_file = b.path("src/lib_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_root_mod.addImport("jpegz", jpegz_mod);

    const lib = b.addLibrary(.{
        .name = "jpegz",
        .linkage = .static,
        .root_module = lib_root_mod,
    });
    b.installArtifact(lib);

    // Validation-only archive: same header, same validation symbols, but its
    // module graph links NO external JPEG-family decoder — so it bundles no
    // nested system `.a` members. That is what makes it linkable at all once
    // the ABI reaches the JXL leg (LLD cannot use nested archive members and
    // Zig escalates its warning to an error), and it gives any validation-only
    // consumer the closure guarantee `checks.validator-closure` already
    // enforces for the probe. Rationale: src/ffi/c_common.zig.
    const validation_lib_root_mod = b.createModule(.{
        .root_source_file = b.path("src/validation_lib_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    validation_lib_root_mod.addImport("jpegz", jpegz_validation_mod);
    const validation_lib = b.addLibrary(.{
        .name = "jpegz-validate",
        .linkage = .static,
        .root_module = validation_lib_root_mod,
    });
    b.installArtifact(validation_lib);

    // ============================================================
    // C ABI: install include/jpegz_core.h (curated) and generate
    // include/jpegz_errno.h (auto from src/core/errors.zig).
    // ============================================================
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

    // docs/FINDING_CODES.md: owner, approval basis and introducing commit for
    // every FindingCode, generated from src/core/finding_provenance.zig.
    // `zig build finding-codes` rewrites it; `zig build test` fails when the
    // committed copy is stale.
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
    // Run only tests whose names contain this text, in every test binary:
    // for timing and bisection. The full suite passes none.
    const test_filters: []const []const u8 = b.option([]const []const u8, "test-filter", "Run only tests whose names contain this text") orelse &.{};
    const provenance_tests = b.addTest(.{
        .filters = test_filters,
        .name = "finding_provenance",
        .root_module = provenance_mod,
    });

    // ============================================================
    // Test runner — three sources of tests:
    //   1. tests/unit/smoke.zig   — public-API wiring
    //   2. src/jpegz.zig          — inline tests (helpers, types)
    //   3. src/core/errors.zig    — inline tests (numeric stability)
    // The `test` step depends on all three; failure of any propagates.
    // ============================================================
    // FLEET FLOOR — tests run ReleaseSafe (fleet finding 2026-07-01, Pattern 3;
    // tiffz and jp2z enforce the same floor). ReleaseFast masks UB — integer
    // overflow, bounds — so a green suite can hide real crashers: jpegls
    // setDefaultThresholds overflowed on valid 16-bit input invisibly, and in
    // 2026-08 three separate decode-path crashes passed every local run while
    // being silent out-of-bounds reads rather than panics.
    //
    // Enforcement is now in THIS FILE (`test_optimize`, default ReleaseSafe),
    // not only in flake.nix. It used to be flake-only, on the reasoning that a
    // per-module `.optimize` could not reach the inline tests — they root on
    // the shared `jpegz` module, which must stay ReleaseFast for the shipped
    // library. `jpegz_test_mod` removes that obstacle: a second module over
    // the same root file, differing only in optimize mode.
    //
    // That gap was not academic. `./test` ran the flake check and was safe,
    // but `zig build test` in the devShell silently ran ReleaseFast — so a dev
    // got weaker guarantees than the CI gate they were trying to predict, and
    // the three crashes above are what that cost.
    //
    // The tests/ suites closed it only on 2026-11-29: until then they
    // imported `jpegz_mod` itself, so a local `zig build test` still compiled
    // the decoder and validator they exercise at ReleaseFast (a probe printed
    // "test-root=ReleaseSafe jpegz=ReleaseFast"). Every suite now imports a
    // test twin, and checks `jpegz.internal.optimize_mode` against
    // `jpegz_test_options`, so a suite wired to the library module fails.
    //
    // Benchmarks and the packaged lib stay ReleaseFast.
    const test_step = b.step("test", "Run unit tests (ReleaseSafe by default; -Dtest-optimize overrides)");
    const test_build_step = b.step("test-build", "Compile all tests without running, for cross-target link verification");
    test_step.dependOn(&check_codes.step);
    test_step.dependOn(&b.addRunArtifact(provenance_tests).step);
    // The optimize mode the jpegz code under test must be built in.
    const test_options = b.addOptions();
    test_options.addOption(std.builtin.OptimizeMode, "optimize", test_optimize);
    const test_options_mod = test_options.createModule();

    // (1) Public smoke suite — imports `jpegz` like any consumer.
    const smoke_mod = b.createModule(.{
        .root_source_file = b.path("tests/unit/smoke.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    smoke_mod.addImport("jpegz", jpegz_test_mod);
    smoke_mod.addImport("jpegz_test_options", test_options_mod);
    linkJpegSystemDeps(smoke_mod, with_libjpeg_oracle, with_jp2_decode, opt_libjpeg_lib, opt_openjpeg_lib);
    const smoke_tests = b.addTest(.{
        .filters = test_filters,
        .name = "smoke",
        .root_module = smoke_mod,
    });
    test_step.dependOn(&b.addRunArtifact(smoke_tests).step);
    test_build_step.dependOn(&smoke_tests.step);

    // (2) Inline tests in the core module itself.
	// Inspecting the provider's enums also emits its C API exports.
	if (with_jxl) linkBrotli(jpegz_test_mod, brotli_link);
    const jpegz_inline_tests = b.addTest(.{
        .filters = test_filters,
        .name = "jpegz_inline",
        .root_module = jpegz_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(jpegz_inline_tests).step);
    test_build_step.dependOn(&jpegz_inline_tests.step);

    // (2b) Cleanroom decode unit tests (each module owns its own tests).
    const bitstream_mod = b.createModule(.{
        .root_source_file = b.path("src/decode/bitstream.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    const bitstream_tests = b.addTest(.{
        .filters = test_filters,
        .name = "decode_bitstream",
        .root_module = bitstream_mod,
    });
    test_step.dependOn(&b.addRunArtifact(bitstream_tests).step);
    test_build_step.dependOn(&bitstream_tests.step);

    const huffman_mod = b.createModule(.{
        .root_source_file = b.path("src/decode/huffman.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    const huffman_tests = b.addTest(.{
        .filters = test_filters,
        .name = "decode_huffman",
        .root_module = huffman_mod,
    });
    test_step.dependOn(&b.addRunArtifact(huffman_tests).step);
    test_build_step.dependOn(&huffman_tests.step);

    const idct_mod = b.createModule(.{
        .root_source_file = b.path("src/decode/idct.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    const idct_tests = b.addTest(.{
        .filters = test_filters,
        .name = "decode_idct",
        .root_module = idct_mod,
    });
    test_step.dependOn(&b.addRunArtifact(idct_tests).step);
    test_build_step.dependOn(&idct_tests.step);

    const last_error_mod = b.createModule(.{
        .root_source_file = b.path("src/core/last_error.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    const last_error_tests = b.addTest(.{
        .filters = test_filters,
        .name = "core_last_error",
        .root_module = last_error_mod,
    });
    test_step.dependOn(&b.addRunArtifact(last_error_tests).step);
    test_build_step.dependOn(&last_error_tests.step);

    const arith_coder_mod = b.createModule(.{
        .root_source_file = b.path("src/decode/arith_coder.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    const arith_coder_tests = b.addTest(.{
        .filters = test_filters,
        .name = "decode_arith_coder",
        .root_module = arith_coder_mod,
    });
    test_step.dependOn(&b.addRunArtifact(arith_coder_tests).step);
    test_build_step.dependOn(&arith_coder_tests.step);

    const jpegls_bitstream_mod = b.createModule(.{
        .root_source_file = b.path("src/decode/jpegls_bitstream.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    const jpegls_bitstream_tests = b.addTest(.{
        .filters = test_filters,
        .name = "decode_jpegls_bitstream",
        .root_module = jpegls_bitstream_mod,
    });
    test_step.dependOn(&b.addRunArtifact(jpegls_bitstream_tests).step);
    test_build_step.dependOn(&jpegls_bitstream_tests.step);

    // The jpegls cleanroom (`src/decode/jpegls.zig`) and its codec
    // helpers (`jpegls_codec.zig`) belong to jpegz_mod via relative
    // @imports from `src/jpegz.zig`'s dispatch. The codec module
    // pulls in the bit reader via the named import `"jpegls_bitstream"`,
    // which we wire on jpegz_mod here so it resolves transitively.
    // Their inline tests run via `jpegz_inline_tests` (no separate
    // test target — that would put their files in two modules and
    // Zig 0.16 rejects it).
    for (jpegz_mods) |m| m.addImport("jpegls_bitstream", jpegls_bitstream_mod);
    // The validation-only module needs it too: `validateAny`'s T.81/T.87 leg
    // runs the same cleanroom walker, and the JPEG family is the largest thing
    // the facade covers. Pure Zig, so the no-external-validator closure gate
    // is unaffected — `tests/cli/no_c_consumer.bash` proves that mechanically.
    for (jpegz_validation_mods) |m| m.addImport("jpegls_bitstream", jpegls_bitstream_mod);

    // Cleanroom decoder modules (baseline.zig etc.) are tested
    // implicitly via the dispatch in src/jpegz.zig — when a fixture
    // matches the cleanroom's supported shape (8-bit, no subsampling,
    // no DRI), the dispatcher routes to it; otherwise falls back to
    // libjpeg_wrapper. Tier 1 fixture coverage is the indirect test
    // surface. (Direct tests would need a separate baseline_mod which
    // creates a module-cycle through jpegz.zig.)

    // (3) Decode test suite (M1.3 — baseline + progressive wrap).
    const decode_mod = b.createModule(.{
        .root_source_file = b.path("tests/unit/decode.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    decode_mod.addImport("jpegz", jpegz_test_mod);
    decode_mod.addImport("jpegz_test_options", test_options_mod);
    linkJpegSystemDeps(decode_mod, with_libjpeg_oracle, with_jp2_decode, opt_libjpeg_lib, opt_openjpeg_lib);
    // ITU-T T.87 Annex E conformance streams and reference images (HP,
    // BSD-3-Clause per CharLS REUSE.toml), staged from the declared charls
    // source input rather than copied into the repository. Without charls
    // (cross-target builds) the module says so and the tests skip.
    const conformance_files = b.addWriteFiles();
    if (with_charls) {
        // Paths under the charls test/data directory; staged flat.
        const names = [_][]const u8{
            "conformance/t8nde0.jls",   "conformance/t8nde3.jls",   "conformance/test8bs2.pgm",
            "conformance/t16e0.jls",    "conformance/t16e3.jls",    "conformance/test16.pgm",
            "conformance/test8.ppm",    "conformance/t8sse0.jls",   "conformance/t8sse3.jls",
            "conformance/t8c0e0.jls",   "conformance/t8c0e3.jls",   "conformance/test8r.pgm",
            "conformance/test8gr4.pgm",
            "test16_rm_5.jls",          "test8_ilv_none_rm_7.jls",
            "test8_ilv_line_rm_7.jls",  "test8_ilv_sample_rm_7.jls", "test8_ilv_sample_rm_300.jls",
        };
        for (names) |name| _ = conformance_files.addCopyFile(
            .{ .cwd_relative = b.fmt("{s}/test/data/{s}", .{ charls_src_path.?, name }) },
            std.fs.path.basename(name),
        );
        _ = conformance_files.add("conformance.zig",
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
        _ = conformance_files.add("conformance.zig",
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
    const jpegls_conformance_mod = b.createModule(.{
        .root_source_file = conformance_files.getDirectory().path(b, "conformance.zig"),
    });
    decode_mod.addImport("jpegls_conformance", jpegls_conformance_mod);
    const decode_tests = b.addTest(.{
        .filters = test_filters,
        .name = "decode",
        .root_module = decode_mod,
    });
    test_step.dependOn(&b.addRunArtifact(decode_tests).step);
    test_build_step.dependOn(&decode_tests.step);

    // (4) Validate test suite (M1.5 — hand-written marker walker).
    const validate_mod = b.createModule(.{
        .root_source_file = b.path("tests/unit/validate.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    validate_mod.addImport("jpegz", jpegz_test_mod);
    validate_mod.addImport("jpegz_test_options", test_options_mod);
    linkJpegSystemDeps(validate_mod, with_libjpeg_oracle, with_jp2_decode, opt_libjpeg_lib, opt_openjpeg_lib);
    const validate_tests = b.addTest(.{
        .filters = test_filters,
        .name = "validate",
        .root_module = validate_mod,
    });
    test_step.dependOn(&b.addRunArtifact(validate_tests).step);
    test_build_step.dependOn(&validate_tests.step);

    // Honest four-way JPEG 2000 / JPEG XL validation facade. This suite uses
    // the validation-only module above, so its link graph cannot inherit the
    // decode/oracle libraries attached to `jpegz_mod`.
    const facade_validation_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/unit/facade_validation.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    if (with_jxl) linkBrotli(facade_validation_test_mod, brotli_link);
    facade_validation_test_mod.addImport("jpegz", jpegz_validation_test_mod);
    facade_validation_test_mod.addImport("jpegz_test_options", test_options_mod);
    const facade_validation_tests = b.addTest(.{
        .filters = test_filters,
        .name = "facade_validation",
        .root_module = facade_validation_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(facade_validation_tests).step);
    const facade_validation_step = b.step("test-facade", "Run the JPEG-family facade validation tests");
    facade_validation_step.dependOn(&b.addRunArtifact(facade_validation_tests).step);
    // Native Brotli is intentionally not smuggled into a Windows artifact.
    // A dedicated cross-Brotli facade target can be added once the flake owns
    // the corresponding mingw library; the existing all-tests cross gate must
    // remain honest and green in the meantime.
    if (target.result.os.tag != .windows) {
        test_build_step.dependOn(&facade_validation_tests.step);
    }

    // Locale parsing / resolution. Uses the validation-only module because
    // i18n is pure Zig and must never be a reason to link a C library; it also
    // keeps this suite runnable on the Windows cross target, unlike the facade
    // suite below.
    const i18n_test_mod = b.createModule(.{
        .root_source_file = b.path("tests/unit/i18n.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    i18n_test_mod.addImport("jpegz", jpegz_validation_test_mod);
    i18n_test_mod.addImport("jpegz_test_options", test_options_mod);
    const i18n_tests = b.addTest(.{
        .filters = test_filters,
        .name = "i18n",
        .root_module = i18n_test_mod,
    });
    test_step.dependOn(&b.addRunArtifact(i18n_tests).step);
    if (target.result.os.tag != .windows) test_build_step.dependOn(&i18n_tests.step);

    // A runnable production-shaped proof artifact. Its root imports only the
    // validation module, which has no decode/oracle library edges. Nix checks
    // its symbols and complete store closure for forbidden JPEG validators.
    const validation_probe_mod = b.createModule(.{
        .root_source_file = b.path("tools/facade_validator_probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    validation_probe_mod.addImport("jpegz", jpegz_validation_mod);
    validation_probe_mod.addAnonymousImport("jp2_fixture", .{
        .root_source_file = b.path("tests/unit/fixtures/jp2_8x8_rgb.jp2"),
    });
    validation_probe_mod.addAnonymousImport("jxl_fixture", .{
        .root_source_file = b.path("tests/unit/fixtures/jxl_delta_palette_valid.jxl"),
    });
    if (with_jxl) linkBrotli(validation_probe_mod, brotli_link);
    const validation_probe = b.addExecutable(.{
        .name = "jpegz-validator-proof",
        .root_module = validation_probe_mod,
    });
    const install_validation_probe = b.addInstallArtifact(validation_probe, .{});
    const install_validation_step = b.step("install-validator", "Install the validation-only closure proof executable");
    install_validation_step.dependOn(&install_validation_probe.step);

    // (5) JPEG 2000 decode test suite (M1.6 — openjpeg wrap).
    const decode_jp2_mod = b.createModule(.{
        .root_source_file = b.path("tests/unit/decode_jp2.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    decode_jp2_mod.addImport("jpegz", jpegz_test_mod);
    decode_jp2_mod.addImport("jpegz_test_options", test_options_mod);
    linkJpegSystemDeps(decode_jp2_mod, with_libjpeg_oracle, with_jp2_decode, opt_libjpeg_lib, opt_openjpeg_lib);
    const decode_jp2_tests = b.addTest(.{
        .filters = test_filters,
        .name = "decode_jp2",
        .root_module = decode_jp2_mod,
    });
    test_step.dependOn(&b.addRunArtifact(decode_jp2_tests).step);
    test_build_step.dependOn(&decode_jp2_tests.step);

    // ============================================================
    // `zig build fuzz` — fuzz harnesses for jpegz.decode and
    // jpegz.validate. Wrapped by `./fuzz` Bash script. Distinct from
    // the `test` step so the long-running fuzz mode (`zig build fuzz
    // --fuzz`) doesn't bloat regular CI.
    //
    // Without `--fuzz` each test replays its seed corpus once — acts
    // as a smoke check that the harness compiles and the corpus is
    // wired correctly. With `--fuzz`, Zig's in-tree libfuzzer drives
    // coverage-guided mutation.
    // ============================================================
    const fuzz_step = b.step("fuzz", "Run fuzz harnesses (use --fuzz for coverage-guided mutation)");

    // Shared seed-corpus module lives next to tests/unit/fixtures/ so
    // its `@embedFile` calls resolve inside its own package. The fuzz
    // harnesses pull it in as `@import("seed")`.
    const seed_corpus_mod = b.createModule(.{
        .root_source_file = b.path("tests/unit/seed_corpus.zig"),
        .target = target,
        .optimize = optimize,
    });

    const fuzz_regressions_mod = fuzzRegressions(b, &.{ "decode_fuzz", "validate_fuzz" });
    const decode_fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tests/fuzz/decode_fuzz.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    decode_fuzz_mod.addImport("jpegz", jpegz_test_mod);
    decode_fuzz_mod.addImport("jpegz_test_options", test_options_mod);
    linkJpegSystemDeps(decode_fuzz_mod, with_libjpeg_oracle, with_jp2_decode, opt_libjpeg_lib, opt_openjpeg_lib);
    decode_fuzz_mod.addImport("seed", seed_corpus_mod);
    decode_fuzz_mod.addImport("jpegls_conformance", jpegls_conformance_mod);
    decode_fuzz_mod.addImport("regressions", fuzz_regressions_mod);
    const decode_fuzz_tests = b.addTest(.{
        .filters = test_filters,
        .name = "decode_fuzz",
        .root_module = decode_fuzz_mod,
    });
    fuzz_step.dependOn(&b.addRunArtifact(decode_fuzz_tests).step);

    const validate_fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tests/fuzz/validate_fuzz.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    validate_fuzz_mod.addImport("jpegz", jpegz_test_mod);
    validate_fuzz_mod.addImport("jpegz_test_options", test_options_mod);
    linkJpegSystemDeps(validate_fuzz_mod, with_libjpeg_oracle, with_jp2_decode, opt_libjpeg_lib, opt_openjpeg_lib);
    validate_fuzz_mod.addImport("seed", seed_corpus_mod);
    validate_fuzz_mod.addImport("jpegls_conformance", jpegls_conformance_mod);
    validate_fuzz_mod.addImport("regressions", fuzz_regressions_mod);
    const validate_fuzz_tests = b.addTest(.{
        .filters = test_filters,
        .name = "validate_fuzz",
        .root_module = validate_fuzz_mod,
    });
    fuzz_step.dependOn(&b.addRunArtifact(validate_fuzz_tests).step);

    // ============================================================
    // C FFI smoke test (M1.7 — exercises include/jpegz_core.h via a
    // tiny C program that links against libjpegz.a). Same exec
    // dogfoods the public ABI the way validate / tiffz will.
    // ============================================================
    const c_smoke_mod = b.createModule(.{
        .target = target,
        .optimize = test_optimize,
        .link_libc = true,
    });
    // The c_smoke executable transitively pulls in libjpeg + openjp2
    // because libjpegz.a uses them. When cross-targeting (musl on
    // Linux), Zig's host NIX_LDFLAGS doesn't apply — we have to point
    // c_smoke at the same -Dlibjpeg-lib / -Dopenjpeg-lib paths the
    // library itself was given. Native builds: these options are
    // unset and Zig finds the libs via the host wrapper-cc.
    if (with_libjpeg_oracle) c_smoke_mod.linkSystemLibrary("jpeg", .{});
    if (with_jp2_decode and opt_openjpeg_lib != null) c_smoke_mod.linkSystemLibrary("openjp2", .{});
    c_smoke_mod.link_libcpp = true; // libjpegz.a pulls in vendored charls (C++)
    // The full archive now also carries the validation half, whose JXL leg
    // reaches libjxlz's Brotli calls for container metadata. This suite is the
    // one place that exercises BOTH ABI halves against one library, so it is
    // the gate that would catch the two archives' symbol sets diverging.
    if (with_jxl) linkBrotli(c_smoke_mod, brotli_link);
    if (opt_libjpeg_lib) |p| c_smoke_mod.addLibraryPath(.{ .cwd_relative = p });
    if (opt_openjpeg_lib) |p| c_smoke_mod.addLibraryPath(.{ .cwd_relative = p });
    const c_smoke = b.addExecutable(.{
        .name = "c_smoke",
        .root_module = c_smoke_mod,
    });
    c_smoke_mod.addCSourceFile(.{
        .file = b.path("tests/cli/smoke.c"),
        .flags = &.{ "-std=c23", "-Wall", "-Wextra", "-Wpedantic" },
    });
    c_smoke_mod.addIncludePath(b.path("include"));
    c_smoke_mod.addIncludePath(generated_errno_h.dirname());
    // C23 #embed needs to reach ../unit/fixtures/ relative to the .c file.
    c_smoke_mod.addIncludePath(b.path("tests"));
    // The FULL archive only — it is the superset, and the two archives are
    // alternatives rather than companions (see src/lib_root.zig: each carries
    // its own last-error slot). This suite exercising both ABI halves against
    // one library is what proves that superset relationship holds.
    c_smoke_mod.linkLibrary(lib);
    test_step.dependOn(&b.addRunArtifact(c_smoke).step);
    test_build_step.dependOn(&c_smoke.step);

    // ============================================================
    // `jpegz` C CLI — the dogfooding consumer of include/jpegz_core.h.
    //
    // Written in C on purpose: C cannot `@import` the Zig module, so
    // bypassing the FFI is inexpressible here rather than merely
    // forbidden. Scope is validation only (U5).
    // ============================================================
    const cli_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // The CLI is validation-only by design, so it links the validation-only
    // archive: no libjpeg, no openjpeg, no CharLS, no libc++. Brotli is the
    // one C dependency it keeps, because libjxlz reads Brotli-compressed JXL
    // container metadata. Linking the full `lib` here instead would drag in
    // the nested system archives that LLD refuses and Zig then fails on.
    if (with_jxl) linkBrotli(cli_mod, brotli_link);
    cli_mod.addCSourceFile(.{
        .file = b.path("src/cli/jpegz.c"),
        // Zig leaves NDEBUG undefined in ReleaseSafe, so the debug banner keys
        // on the actual optimize mode instead.
        .flags = &.{ "-std=c23", "-Wall", "-Wextra", "-Wpedantic", if (optimize == .Debug) "-DJPEGZ_DEBUG_BUILD=1" else "-DJPEGZ_DEBUG_BUILD=0" },
    });
    cli_mod.addIncludePath(b.path("include"));
    cli_mod.addIncludePath(generated_errno_h.dirname());
    cli_mod.linkLibrary(validation_lib);

    const cli_exe = b.addExecutable(.{
        .name = "jpegz",
        .root_module = cli_mod,
    });
    b.installArtifact(cli_exe);
    test_build_step.dependOn(&cli_exe.step);

    // The CLI surface suite is Bash-driven (argument discipline, exit codes,
    // stdin, spaced paths, ANSI suppression) — things only reachable by
    // running the built binary as a black box.
    const cli_tests = b.addSystemCommand(&.{ "bash", "tests/cli/validate_cli.bash" });
    cli_tests.addFileArg(cli_exe.getEmittedBin());
    cli_tests.addArg(@tagName(optimize));
    cli_tests.step.dependOn(&cli_exe.step);
    test_step.dependOn(&cli_tests.step);

    // Corruption-coverage statistics are std-only. The Bash driver is checked
    // with fakes, so this does not fetch corruption-reader or run a campaign.
    const coverage_mod = b.createModule(.{
        .root_source_file = b.path("tools/coverage_stats.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    const coverage_tests = b.addTest(.{
        .filters = test_filters,
        .name = "coverage_stats",
        .root_module = coverage_mod,
    });
    test_step.dependOn(&b.addRunArtifact(coverage_tests).step);
    test_build_step.dependOn(&coverage_tests.step);
    const coverage_exe = b.addExecutable(.{
        .name = "jpegz-coverage-stats",
        .root_module = coverage_mod,
    });
    const coverage_install = b.addInstallArtifact(coverage_exe, .{});
    b.step("coverage-stats", "Build the corruption-coverage statistics tool").dependOn(&coverage_install.step);
    const coverage_cli = b.addSystemCommand(&.{ "bash", "tests/cli/corruption_coverage.bash" });
    coverage_cli.addFileArg(coverage_exe.getEmittedBin());
    coverage_cli.step.dependOn(&coverage_exe.step);
    test_step.dependOn(&coverage_cli.step);
    // Shell entry must not `zig fetch` libjxlz when that pin is already cached.
    const seed_cache = b.addSystemCommand(&.{ "bash", "tests/cli/seed_libjxlz_cache.bash" });
    test_step.dependOn(&seed_cache.step);
	const fuzz_cli = b.addSystemCommand(&.{ "bash", "tests/cli/fuzz.bash" });
	test_step.dependOn(&fuzz_cli.step);
	// A saved crash record must decode to the exact crash bytes.
	const fuzz_save_cli = b.addSystemCommand(&.{ "bash", "tests/cli/fuzz-save-crash.bash" });
	test_step.dependOn(&fuzz_save_cli.step);
	// ./test must not publish Nix result links into the checkout.
	const test_entry_cli = b.addSystemCommand(&.{ "bash", "tests/cli/test-entry.bash" });
	test_step.dependOn(&test_entry_cli.step);
	// Pre-build sibling-pin freshness gate, against local Git fixtures.
	const freshness_cli = b.addSystemCommand(&.{ "bash", "tests/cli/dependency-freshness.bash" });
	test_step.dependOn(&freshness_cli.step);
    // ============================================================
    // `zig build cleanroom-diff` — non-committed analysis tool that
    // walks a directory of JPEGs and diffs cleanroom vs. wrapper
    // output per-file. Source lives in scratch/ (gitignored). Skip
    // if the file isn't present (so a fresh checkout doesn't fail).
    // ============================================================
    if (std.Io.Dir.cwd().access(b.graph.io, "scratch/cleanroom_diff.zig", .{})) {
        // The diff binary lives in scratch/ (gitignored) and consumes
        // jpegz's public test surface (jpegz.internal.cleanroomDecode +
        // jpegz.internal.wrapperDecode) so it doesn't need to load
        // baseline / libjpeg_wrapper as separate modules — the existing
        // jpegz module covers everything.
        const diff_mod = b.createModule(.{
            .root_source_file = b.path("scratch/cleanroom_diff.zig"),
            .target = target,
            .optimize = optimize,
        });
        diff_mod.addImport("jpegz", jpegz_mod);
        linkJpegSystemDeps(diff_mod, with_libjpeg_oracle, with_jp2_decode, opt_libjpeg_lib, opt_openjpeg_lib);
        const diff_exe = b.addExecutable(.{
            .name = "cleanroom-diff",
            .root_module = diff_mod,
        });
        const diff_step = b.step("cleanroom-diff", "Build the scratch/ cleanroom-diff harness");
        diff_step.dependOn(&b.addInstallArtifact(diff_exe, .{}).step);
    } else |_| {}

    if (std.Io.Dir.cwd().access(b.graph.io, "scratch/diag_one.zig", .{})) {
        const diag_mod = b.createModule(.{
            .root_source_file = b.path("scratch/diag_one.zig"),
            .target = target,
            .optimize = optimize,
        });
        diag_mod.addImport("jpegz", jpegz_mod);
        linkJpegSystemDeps(diag_mod, with_libjpeg_oracle, with_jp2_decode, opt_libjpeg_lib, opt_openjpeg_lib);
        const diag_exe = b.addExecutable(.{
            .name = "diag-one",
            .root_module = diag_mod,
        });
        const diag_step = b.step("diag-one", "Single-file decoder diagnostic (scratch/diag_one.zig)");
        diag_step.dependOn(&b.addInstallArtifact(diag_exe, .{}).step);
    } else |_| {}

    if (std.Io.Dir.cwd().access(b.graph.io, "scratch/pixel_diff.zig", .{})) {
        const pd_mod = b.createModule(.{
            .root_source_file = b.path("scratch/pixel_diff.zig"),
            .target = target,
            .optimize = optimize,
        });
        pd_mod.addImport("jpegz", jpegz_mod);
        linkJpegSystemDeps(pd_mod, with_libjpeg_oracle, with_jp2_decode, opt_libjpeg_lib, opt_openjpeg_lib);
        const pd_exe = b.addExecutable(.{
            .name = "pixel-diff",
            .root_module = pd_mod,
        });
        const pd_step = b.step("pixel-diff", "Per-pixel cleanroom-vs-wrapper diff (scratch/pixel_diff.zig)");
        pd_step.dependOn(&b.addInstallArtifact(pd_exe, .{}).step);
    } else |_| {}

    if (std.Io.Dir.cwd().access(b.graph.io, "scratch/dump_coefs_jpegz.zig", .{})) {
        const dc_mod = b.createModule(.{
            .root_source_file = b.path("scratch/dump_coefs_jpegz.zig"),
            .target = target,
            .optimize = optimize,
        });
        dc_mod.addImport("jpegz", jpegz_mod);
        linkJpegSystemDeps(dc_mod, with_libjpeg_oracle, with_jp2_decode, opt_libjpeg_lib, opt_openjpeg_lib);
        const dc_exe = b.addExecutable(.{
            .name = "dump-coefs-jpegz",
            .root_module = dc_mod,
        });
        const dc_step = b.step("dump-coefs-jpegz", "Dump progressive cleanroom natural-order coefs (scratch/dump_coefs_jpegz.zig)");
        dc_step.dependOn(&b.addInstallArtifact(dc_exe, .{}).step);
    } else |_| {}

    if (std.Io.Dir.cwd().access(b.graph.io, "scratch/bench_one.zig", .{})) {
        const b1_mod = b.createModule(.{
            .root_source_file = b.path("scratch/bench_one.zig"),
            .target = target,
            .optimize = optimize,
        });
        b1_mod.addImport("jpegz", jpegz_mod);
        linkJpegSystemDeps(b1_mod, with_libjpeg_oracle, with_jp2_decode, opt_libjpeg_lib, opt_openjpeg_lib);
        const b1_exe = b.addExecutable(.{
            .name = "bench-one",
            .root_module = b1_mod,
        });
        const b1_step = b.step("bench-one", "Single-file decode timing harness (scratch/bench_one.zig)");
        b1_step.dependOn(&b.addInstallArtifact(b1_exe, .{}).step);
    } else |_| {}
}

/// Saved fuzz crash inputs, replayed as corpus entries by the matching
/// harness. Each file in tests/fuzz/regressions/<harness>/ is the exact byte
/// stream Zig's fuzzer recorded in .zig-cache/f/crash; ./fuzz saves it there
/// when a campaign fails. Replaying the bytes needs neither the seed nor the
/// coverage history, so the input stays reproducible after any code change.
/// Discovery is mechanical: dropping a file in the directory adds it.
fn fuzzRegressions(b: *std.Build, harnesses: []const []const u8) *std.Build.Module {
    const io = b.graph.io;
    const files = b.addWriteFiles();
    var index: std.ArrayList(u8) = .empty;
    index.appendSlice(b.allocator, "// Generated by build.zig from tests/fuzz/regressions/.\n") catch @panic("OOM");
    for (harnesses) |harness| {
        const dir_path = b.fmt("tests/fuzz/regressions/{s}", .{harness});
        var names: std.ArrayList([]const u8) = .empty;
        if (b.build_root.handle.openDir(io, dir_path, .{ .iterate = true })) |dir_value| {
            var dir = dir_value;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch |err| std.debug.panic("cannot list {s}: {t}", .{ dir_path, err })) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".bin")) continue;
                for (entry.name) |c| {
                    if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-'))
                        std.debug.panic("fuzz regression file name must be [A-Za-z0-9._-]: {s}/{s}", .{ dir_path, entry.name });
                }
                names.append(b.allocator, b.dupe(entry.name)) catch @panic("OOM");
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => std.debug.panic("cannot open {s}: {t}", .{ dir_path, err }),
        }
        std.mem.sortUnstable([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, c: []const u8) bool {
                return std.mem.order(u8, a, c) == .lt;
            }
        }.lessThan);
        index.print(b.allocator, "pub const {s} = [_][]const u8{{\n", .{harness}) catch @panic("OOM");
        for (names.items) |name| {
            const rel = b.fmt("{s}/{s}", .{ harness, name });
            _ = files.addCopyFile(b.path(b.fmt("{s}/{s}", .{ dir_path, name })), rel);
            index.print(b.allocator, "    @embedFile(\"{s}\"),\n", .{rel}) catch @panic("OOM");
        }
        index.appendSlice(b.allocator, "};\n") catch @panic("OOM");
    }
    return b.createModule(.{ .root_source_file = files.add("regressions.zig", index.items) });
}

/// How executables and tests get Brotli: compiled from the pinned source,
/// or system libraries in an optional directory.
const BrotliLink = union(enum) {
    vendored: *std.Build.Step.Compile,
    system: ?[]const u8,
};

/// Brotli's common, decoder and encoder sources (google/brotli c/), as one
/// static library built by Zig for `target`. The list is explicit so that a
/// source bump which adds or drops a file fails here instead of linking a
/// partial library.
fn vendoredBrotli(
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
        "backward_references.c", "backward_references_hq.c", "bit_cost.c",         "block_splitter.c",
        "brotli_bit_stream.c",   "cluster.c",                "command.c",          "compound_dictionary.c",
        "compress_fragment.c",   "compress_fragment_two_pass.c", "dictionary_hash.c", "encode.c",
        "encoder_dict.c",        "entropy_encode.c",         "fast_log.c",         "histogram.c",
        "literal_cost.c",        "memory.c",                 "metablock.c",        "static_dict.c",
        "static_dict_lut.c",     "static_init.c",            "utf8_util.c",
    } });
    return b.addLibrary(.{ .name = "brotli", .root_module = mod, .linkage = .static });
}
