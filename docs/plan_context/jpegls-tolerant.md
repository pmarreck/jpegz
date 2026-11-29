# Tolerant JPEG-LS decoding: scope and evidence, 2026-11-29

## Why

The owner's rule for tolerant decoding (2026-11-28: "yes, we want tolerant
decoding to keep going. That's literally what the word tolerant means.")
now holds on every DCT path and on SOF3 lossless. A fault inside a scan's
data records its FAIL and abandons only the rest of that restart interval,
or of the scan when there are no restarts, and decoding continues. The
lenient-decode gap against libjpeg-turbo is down to one file (t3516, which
waits on the owner's unequal-component-size decision).

The JPEG-LS (T.87) decoder has no tolerant handling yet. libjpeg-turbo does
not decode JPEG-LS, so the gap measurement never counted these files.

## Evidence (sweep of 101 JPEG fixtures and 5,000 mutants, jpegz 7dcd82e)

Tolerant decodes of JPEG-LS mutants that return no picture:

| Error | Last FAIL recorded | Files |
|---|---|---|
| BackendError | jpegls_golomb_code_invalid | 123 |
| BackendError | insufficient_data | 82 |
| InvalidMarker | none | 42 |
| TruncatedStream | none | 24 |
| UnsupportedPrecision | none | 15 |
| BackendError | jpegls_invalid_run_mode | 8 |
| BackendError | restart_marker_unexpected | 5 |
| BackendError | jpegls_mapping_table_undefined | 5 |
| BackendError | jpegls_context_table_invalid | 3 |

The first two rows, 205 files in all, are the "record, then give up"
pattern the Huffman paths just lost. The untyped rows (InvalidMarker,
TruncatedStream with no FAIL) need triage. Some are header damage with no
decodable picture, which validation's marker walk already reports.

## Proposed design (not built)

1. **Abandonment.** After a data fault's FAIL is recorded, the rest of the
   restart interval (T.87 with DRI), or of the scan without restarts, is
   abandoned. Decoding resumes at the next RST, where T.87 re-initializes
   the context variables, run state and coder, as on the DCT paths.
2. **Fill.** Abandoned samples reconstruct with zero prediction error, as
   SOF3 reconstructs an abandoned interval with zero differences: each
   sample is its predictor value, computed from its neighbors, with no
   context update. This is deterministic and does not invent texture.
   A constant fill is the alternative; it is simpler but leaves seams.
3. **Oracle.** For SOF3 the oracle was libjpeg-turbo decoding the same file
   with the damaged interval recoded as all-zero differences. The JPEG-LS
   analogue needs an encoder that writes a chosen interval with zero
   errors. Whether CharLS (already a build-time oracle) can be driven to
   do that, or a small purpose-built writer is needed, is the first thing
   to settle.
4. Strict decoding is unchanged.

## Prerequisite

src/decode/jpegls.zig holds 1,340 code lines, over the 500-line gate.
Split it into coherent, independently testable modules with no behavior
change before the tolerant work touches it.
