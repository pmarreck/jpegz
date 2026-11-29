# JPEG XL validation fixture provenance

These three fixtures were copied without modification from the labeled-good
corpus at exact `libjxlz` commit
`5e8f9d68152ae8a70cb823061f4b6c733eb09166`:

| Local fixture | libjxlz source | SHA-256 | Expected strict result |
|---|---|---|---|
| `jxl_delta_palette_valid.jxl` | `tests/corpus/labeled/good/delta_palette.jxl` | `00e24cc453cdf84897d62b0aafc7a9f7024205bbce1922e99d7ad0003759ae7c` | valid |
| `jxl_patches_lossless_unsupported.jxl` | `tests/corpus/labeled/good/patches_lossless.jxl` | `2a47b6766264ac6243a43bbb85684688717591bb3bd9b4c2db56226192418b4e` | unsupported |
| `jxl_bicycles_indeterminate.jxl` | `tests/corpus/labeled/good/bicycles.jxl` | `8ef03ccccb45bdb5f3d37c9a4c392f745e3e4ad7f4ffc2cbc1e1ba68487a75a6` | indeterminate |

The latter two are valid files whose current leaf implementation cannot fully
validate. They are controls against the dangerous promotion of unsupported or
indeterminate input to valid or corrupt.

## Crafted-input regression (2026-11-29)

`jxl_palette_meta_underflow_corrupt.jxl` (59 bytes, SHA-256
`d57c0f7d91e82a0b5ca0a3034e01731dcb090cf2961855e88b5619cf6ebefb00`) is
libjxlz's reproducer for its commit `0c467d06`, captured from `buildStream`
in libjxlz's `src/capi/palette_meta_channels_test.zig` and handed to jpegz
by libjxlz. It is `lossless_4x4.jxl`'s codestream and frame headers around
one section. That section's modular header lists four palette transforms:
three single-channel palettes (begin_c 0, 2 and 4), which leave three equal
2x1 meta channels, then one palette over those three meta channels. 32 zero
bytes follow.

Before libjxlz `0c467d06`, reading that header underflowed the meta
channel count (`2 - nb` in unsigned arithmetic) and aborted the process
with "panic: integer overflow". jpegz at libjxlz `1d3c7b20` did too, as
did validate through it. From `0c467d06` on, it validates as corrupt
(libjxlz reports `invalid_ans_state` from the zero bytes). djxl 0.12.0
rejects it as well. The test pins only the verdict class (corrupt, no
abort): the specific finding comes from the filler, not the palettes.
