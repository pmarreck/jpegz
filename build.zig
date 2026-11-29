//! jpegz's build: options, the jpegz modules and the static libraries.
//! The other parts are in build_steps/, one file each: the shared context
//! (ctx.zig), Brotli, the native C libraries, generated files, the test
//! suites, the fuzz harnesses, the C ABI's consumers, the remaining checks
//! and the scratch/ analysis tools.

const std = @import("std");
const Ctx = @import("build_steps/ctx.zig").Ctx;
const brotli = @import("build_steps/brotli.zig");
const native = @import("build_steps/native.zig");
const generated = @import("build_steps/generated.zig");
const tests = @import("build_steps/tests.zig");
const fuzz = @import("build_steps/fuzz.zig");
const c_abi = @import("build_steps/c_abi.zig");
const checks = @import("build_steps/checks.zig");
const scratch_tools = @import("build_steps/scratch_tools.zig");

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
    // "correctness first, worry about speed later"). The history is in
    // build_steps/tests.zig.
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
    // No I/O — pure decode logic. The C FFI and any consumer
    // (validate, tiffz) sit on top of this.
    // ============================================================
    const jpegz_mod = b.addModule("jpegz", .{
        .root_source_file = b.path("src/jpegz.zig"),
        .target = target,
        .optimize = optimize,
    });

    const brotli_cfg = brotli.configure(b, target, optimize);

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
    // source (`-Dbrotli-src`, build_steps/brotli.zig), so every target can carry JXL.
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
    brotli.addIncludes(libjxlz_mod, brotli_cfg.include_dir);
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

    // libjpeg-turbo, openjpeg and charls (build_steps/native.zig).
    const native_libs = native.attach(b, target, optimize, &jpegz_mods, with_charls, with_jp2_decode);

    // The JPEG-LS bit reader is its own module: the codec (jpegls_codec.zig,
    // reached through src/jpegz.zig's dispatch) imports it as
    // "jpegls_bitstream", so it is wired onto every jpegz module here, and
    // its own tests run from build_steps/tests.zig. The validation-only modules
    // need it too: `validateAny`'s T.81/T.87 leg runs the same cleanroom
    // walker. Pure Zig, so the no-external-validator closure gate is
    // unaffected (tests/cli/no_c_consumer.bash proves that mechanically).
    //
    // One module per optimize mode, like the jpegz modules themselves: the
    // library modules take it at `optimize`, the test twins (and its own
    // tests) at `test_optimize`. A single module at test_optimize used to
    // serve both, so a build without -Doptimize compiled this one module of
    // the ReleaseFast library at ReleaseSafe.
    const jpegls_bitstream_mod = b.createModule(.{
        .root_source_file = b.path("src/decode/jpegls_bitstream.zig"),
        .target = target,
        .optimize = optimize,
    });
    const jpegls_bitstream_test_mod = b.createModule(.{
        .root_source_file = b.path("src/decode/jpegls_bitstream.zig"),
        .target = target,
        .optimize = test_optimize,
    });
    jpegz_mod.addImport("jpegls_bitstream", jpegls_bitstream_mod);
    jpegz_validation_mod.addImport("jpegls_bitstream", jpegls_bitstream_mod);
    jpegz_test_mod.addImport("jpegls_bitstream", jpegls_bitstream_test_mod);
    jpegz_validation_test_mod.addImport("jpegls_bitstream", jpegls_bitstream_test_mod);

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

    // Run only tests whose names contain this text, in every test binary:
    // for timing and bisection. The full suite passes none.
    const test_filters: []const []const u8 = b.option([]const []const u8, "test-filter", "Run only tests whose names contain this text") orelse &.{};
    const gen = generated.add(b, lib, test_filters);

    const c: Ctx = .{
        .b = b,
        .target = target,
        .optimize = optimize,
        .test_optimize = test_optimize,
        .with_charls = with_charls,
        .with_libjpeg_oracle = with_libjpeg_oracle,
        .with_jxl = with_jxl,
        .with_jp2_decode = with_jp2_decode,
        .native = native_libs,
        .brotli_link = brotli_cfg.link,
        .test_filters = test_filters,
        .jpegz = jpegz_mod,
        .jpegz_test = jpegz_test_mod,
        .jpegz_validation = jpegz_validation_mod,
        .jpegz_validation_test = jpegz_validation_test_mod,
    };
    const t = tests.add(c, gen, jpegls_bitstream_test_mod);
    fuzz.add(c, t);
    c_abi.add(c, t, .{ .full = lib, .validation = validation_lib, .errno_h = gen.errno_h });
    checks.add(c, t);
    scratch_tools.add(c);
}
