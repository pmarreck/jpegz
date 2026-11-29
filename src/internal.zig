//! Test and oracle entry points (`jpegz.internal`): direct access to each
//! cleanroom decoder, the libjpeg-turbo/OpenJPEG/CharLS wrappers and
//! validation internals, for jpegz's own tests and diagnostics. Not part
//! of the stable public API. Split from jpegz.zig (2026-11-29) to keep that
//! file under the line gate; the public name is unchanged.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("jpegz_build_options");
const jpegz = @import("jpegz.zig");
const DecodeError = jpegz.DecodeError;

/// The optimize mode this copy of jpegz was compiled in. Each test suite
/// compares it with the mode build.zig says the code under test must have
/// (`jpegz_test_options`): a suite that imports the ReleaseFast library
/// module instead of its test twin then fails, rather than silently running
/// the decoder without safety checks.
pub const optimize_mode = @import("builtin").mode;
const DecodeOptions = jpegz.DecodeOptions;
const Image = jpegz.Image;
const FindingsSink = jpegz.FindingsSink;

/// Decode via the cleanroom baseline path, attaching a
/// `FindingsSink` so spec-deviation findings (extraneous bytes,
/// premature EOI with recovered data, etc.) are surfaced as warns.
/// This is the entry point validate(...) will use once cleanroom
/// becomes the source of truth for warnings on owned variants.
pub fn cleanroomDecodeWithFindings(
    allocator: Allocator,
    data: []const u8,
    sink: *FindingsSink,
) DecodeError!Image {
    const baseline = @import("decode/baseline.zig");
    return baseline.decodeWithOptions(allocator, data, .{ .findings_sink = sink });
}

/// Lenient baseline cleanroom: tolerates truncated entropy data
/// (returns partial pixels + emits a `Finding(.warn,
/// .insufficient_data)` via the sink instead of erroring).
/// Mirror of libjpeg-turbo's `JWRN_HIT_MARKER` / `JWRN_JPEG_EOF`
/// recovery behavior. The default `cleanroomDecode` stays strict.
pub fn cleanroomDecodeLenientWithFindings(
    allocator: Allocator,
    data: []const u8,
    sink: *FindingsSink,
) DecodeError!Image {
    const baseline = @import("decode/baseline.zig");
    return baseline.decodeWithOptions(allocator, data, .{
        .findings_sink = sink,
        .lenient = true,
    });
}

pub fn cleanroomDecode(allocator: Allocator, data: []const u8) DecodeError!Image {
    return @import("decode/baseline.zig").decode(allocator, data);
}
pub fn cleanroomDecodeWithOptions(
    allocator: Allocator,
    data: []const u8,
    options: DecodeOptions,
) DecodeError!Image {
    const baseline = @import("decode/baseline.zig");
    return baseline.decodeWithOptions(allocator, data, .{ .threads = options.threads });
}
pub fn progressiveDecode(allocator: Allocator, data: []const u8) DecodeError!Image {
    return @import("decode/progressive.zig").decode(allocator, data);
}
/// Progressive cleanroom decode that emits a `Finding(.warn,
/// .insufficient_data)` for each recovered truncated restart interval
/// (or scan without restarts). This helper opts into recovery;
/// `progressiveDecode` rejects truncation by default.
pub fn progressiveDecodeWithFindings(
    allocator: Allocator,
    data: []const u8,
    sink: *FindingsSink,
) DecodeError!Image {
    const progressive = @import("decode/progressive.zig");
    return progressive.decodeWithOptions(allocator, data, .{ .findings_sink = sink, .lenient = true });
}
/// Progressive cleanroom decode with lenient RST recovery: emits
/// `restart_marker_unexpected` / `restart_marker_missing` warns
/// and resyncs the entropy stream instead of returning
/// `error.InvalidMarker` on RST cycle drift or missing markers.
/// Mirrors `cleanroomDecodeLenientWithFindings` for SOF2.
pub fn progressiveDecodeLenientWithFindings(
    allocator: Allocator,
    data: []const u8,
    sink: *FindingsSink,
) DecodeError!Image {
    const progressive = @import("decode/progressive.zig");
    return progressive.decodeWithOptions(allocator, data, .{
        .findings_sink = sink,
        .lenient = true,
    });
}
pub fn losslessDecode(allocator: Allocator, data: []const u8) DecodeError!Image {
    return @import("decode/lossless.zig").decode(allocator, data);
}
/// Lossless cleanroom decode that emits a `Finding(.warn,
/// .extraneous_bytes_before_marker)` when the pre-SOS marker
/// walker scans past garbage bytes. Sample-stream tolerance is
/// NOT added (a missing sample would cascade through the
/// predictor chain). All other tolerance sites are silent in v1.
pub fn losslessDecodeWithFindings(
    allocator: Allocator,
    data: []const u8,
    sink: *FindingsSink,
) DecodeError!Image {
    const lossless = @import("decode/lossless.zig");
    return lossless.decodeWithOptions(allocator, data, .{ .findings_sink = sink });
}
/// SOF3 syntax validation, the codec check `validate` runs for
/// lossless Huffman files, without the marker walk in front of it.
/// Tests use it to reach decoded-value findings for tables the walk
/// would already reject.
pub fn losslessValidateWithFindings(data: []const u8, sink: *FindingsSink) DecodeError!void {
    const lossless = @import("decode/lossless.zig");
    return lossless.validate(sink.allocator, data, sink);
}
/// Lossless cleanroom decode with lenient RST recovery. Same
/// shape as `progressiveDecodeLenientWithFindings`.
pub fn losslessDecodeLenientWithFindings(
    allocator: Allocator,
    data: []const u8,
    sink: *FindingsSink,
) DecodeError!Image {
    const lossless = @import("decode/lossless.zig");
    return lossless.decodeWithOptions(allocator, data, .{
        .findings_sink = sink,
        .lenient = true,
    });
}
/// Diagnostic-only: decode a progressive JPEG and return the post-
/// entropy quantized coefficients in natural order (un-zig-zagged),
/// matching the layout of libjpeg-turbo's `jpeg_read_coefficients()`.
/// Used by scratch/dump_coefs_jpegz.zig for byte-level diff against
/// libjpeg's output. NOT part of the stable ABI.
pub const ProgCoefDump = @import("decode/progressive.zig").CoefDump;
pub fn progressiveDecodeAndDumpCoefs(allocator: Allocator, data: []const u8) DecodeError!ProgCoefDump {
    return @import("decode/progressive.zig").decodeAndDumpCoefs(allocator, data);
}
pub fn wrapperDecode(allocator: Allocator, data: []const u8) DecodeError!Image {
    if (comptime build_options.with_libjpeg_oracle) {
        return @import("ffi/libjpeg_wrapper.zig").decode(allocator, data);
    } else return error.NotImplemented;
}
/// Arithmetic-coded JPEG decode (SOF9 / SOF10). Returns
/// `error.NotImplemented` until B1 lands; tests calling this
/// entry point use that as their RED gate.
/// Diagnostic: dump per-block coefs from the arith SOF9 cleanroom.
/// Output mirrors libjpeg-turbo's `jpeg_read_coefficients`.
pub const ArithCoefDump = @import("decode/arith_decode.zig").CoefDump;
pub fn arithDumpCoefsSof9(allocator: Allocator, data: []const u8) DecodeError!ArithCoefDump {
    return @import("decode/arith_decode.zig").dumpCoefsSof9(allocator, data);
}
/// Diagnostic: dump per-block coefs from libjpeg-turbo via
/// `jpeg_read_coefficients` — RAW, natural order, pre-dequant.
/// Gated on the libjpeg oracle; an empty type when -Dwith-libjpeg-oracle=false.
pub const WrapperCoefDump = if (build_options.with_libjpeg_oracle) @import("ffi/libjpeg_wrapper.zig").CoefDump else struct {};
pub fn wrapperDumpCoefs(allocator: Allocator, data: []const u8) DecodeError!WrapperCoefDump {
    if (comptime build_options.with_libjpeg_oracle) {
        return @import("ffi/libjpeg_wrapper.zig").dumpCoefs(allocator, data);
    } else return error.NotImplemented;
}
pub fn arithDecode(allocator: Allocator, data: []const u8) DecodeError!Image {
    return @import("decode/arith_decode.zig").decode(allocator, data);
}
/// SOF9 arithmetic cleanroom decode that emits findings into the
/// supplied sink. The Q-coder explicitly supplies zero bits past
/// markers (T.81 §F.1.4), so the only emit site today is
/// `extraneous_bytes_before_marker` in the SOF9 walker. SOF10/SOF11
/// have no findings to surface in v1.
pub fn arithDecodeWithFindings(
    allocator: Allocator,
    data: []const u8,
    sink: *FindingsSink,
) DecodeError!Image {
    const arith = @import("decode/arith_decode.zig");
    return arith.decodeWithOptions(allocator, data, .{ .findings_sink = sink });
}
/// JPEG-LS (SOF55) cleanroom decode with `FindingsSink`. The only
/// emit site in v1 is `extraneous_bytes_before_marker` in the
/// marker walker; entropy decode itself is fixed-pixel-count and
/// gets zero-padded bits past EOF (T.87 §A.5.3) — no
/// `insufficient_data` equivalent.
pub fn jpeglsDecodeWithFindings(
    allocator: Allocator,
    data: []const u8,
    sink: *FindingsSink,
) DecodeError!Image {
    const jpegls = @import("decode/jpegls.zig");
    return jpegls.decodeWithOptions(allocator, data, .{ .findings_sink = sink });
}
/// Direct charls wrapper decode — bypasses dispatcher's cleanroom
/// preference so tests can compare cleanroom output to charls
/// reference output on the same fixture.
pub fn charlsDecode(allocator: Allocator, data: []const u8) DecodeError!Image {
    return @import("ffi/charls_wrapper.zig").decode(allocator, data);
}
