//! What the parts of jpegz's build share: the target, the optimize modes,
//! the jpegz modules, and the C-library options and links.

const std = @import("std");
const brotli = @import("brotli.zig");
const native = @import("native.zig");

pub const Ctx = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    /// The shipped artifacts' mode (ReleaseFast unless -Doptimize).
    optimize: std.builtin.OptimizeMode,
    /// The tests' mode (ReleaseSafe unless -Dtest-optimize or -Doptimize).
    test_optimize: std.builtin.OptimizeMode,
    with_charls: bool,
    with_libjpeg_oracle: bool,
    with_jxl: bool,
    with_jp2_decode: bool,
    native: native.Native,
    brotli_link: brotli.Link,
    /// -Dtest-filter, applied to every test binary.
    test_filters: []const []const u8,
    /// The library module and its test twin (same root and configuration,
    /// built in `test_optimize`), and the same pair for the validation-only
    /// module. Test suites import the twins, never the library modules.
    jpegz: *std.Build.Module,
    jpegz_test: *std.Build.Module,
    jpegz_validation: *std.Build.Module,
    jpegz_validation_test: *std.Build.Module,

    /// libjpeg / openjpeg onto an artifact's root module (native.zig).
    pub fn linkJpegSystemDeps(self: Ctx, mod: *std.Build.Module) void {
        native.linkJpegSystemDeps(mod, self.native, self.with_libjpeg_oracle, self.with_jp2_decode);
    }

    /// Brotli onto an artifact's root module, when the JPEG XL leg is built.
    pub fn linkBrotli(self: Ctx, mod: *std.Build.Module) void {
        if (self.with_jxl) brotli.link(mod, self.brotli_link);
    }

    /// A test binary over `root_module`, honoring -Dtest-filter.
    pub fn addTest(self: Ctx, name: []const u8, root_module: *std.Build.Module) *std.Build.Step.Compile {
        return self.b.addTest(.{ .filters = self.test_filters, .name = name, .root_module = root_module });
    }
};
