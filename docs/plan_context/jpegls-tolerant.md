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

## Built (2026-11-29)

1. **Abandonment.** After a data fault's finding is recorded, the rest of
   the restart interval, or of the scan without restarts, is abandoned
   (`jpegls_report.Tolerance`). Decoding resumes just past the next RSTm,
   where T.87 re-initializes the context variables, run state and coder,
   so every later interval decodes exactly as in the intact stream.
2. **Fill.** Each abandoned sample is predicted from its neighbors by the
   MED predictor alone (T.87 A.4.1), with no context correction, since the
   contexts after a fault are unknown. This follows the SOF3 precedent
   (zero differences), is deterministic, and does not invent texture.
3. **Restart boundaries.** A wrong RSTm is FAIL 57 and decoding resumes
   past it. As on the DCT paths, the expected index then advances by one,
   so one damaged marker byte costs one finding. A missing RSTm is FAIL
   56, and the scan's data ends there: its remaining intervals are filled
   without further findings. After an abandoned interval, the next RSTm
   resumes decoding whatever its index; an unexpected index is FAIL 57.
4. **Starvation.** Reads past the entropy data are reported once, as the
   truncation they are, with the fault they caused.
5. **Oracle.** For the conformance streams with a restart every 7 lines
   (all three interleave modes), damage inside interval 1. Every row
   outside it equals the intact stream's decode exactly. Inside it, the
   rows after the fault follow a MED reference written from T.87 A.2.1's
   neighbor rules, independent of the decoder's line buffers.
6. Strict decoding is unchanged. Validation runs the decoder tolerantly,
   as it runs the others, so the scans after a fault are judged.

Sweep result (101 JPEG fixtures and 5,000 mutants): no report changes;
218 more JPEG-LS mutants decode tolerantly. Left for triage: 42
InvalidMarker and 24 TruncatedStream stops with no finding, 15
unsupported precisions, 5 undefined mapping tables and 3 invalid context
tables. Some of these are header damage that leaves no decodable picture.

Prerequisite, done: src/decode/jpegls.zig (1,340 code lines) was split
into markers, mapping and scan modules with no behavior change (e02ea9f);
the scan reporting and tolerance state live in jpegls_report.zig.

## Triage of the stops left after the tolerant mode (2026-11-29 evening)

Traced to the first error site with a Debug build:

- **Undefined or invalid mapping table (5).** The scan's samples decode;
  only the lookup is missing. Tolerant decoding now records the FAIL (124,
  or 126 for a table of the wrong size) and returns the samples unmapped,
  for every component of the scan, consulting no table.
- **Scan headers (34): an SOS Cs that the SOF does not declare (17), an SOS
  length too short or past the data (9), Ns of 0 or above 4 (8).** All 34
  are single-scan frames, so skipping the scan, as the DCT paths do, would
  only turn "no picture" into an all-zero one. It matters for a frame with
  one scan per component (ILV 0), where the other components survive;
  built below.

## Invalid JPEG-LS scan headers (validate ruling, 2026-11-29; built)

The walk typed only an undeclared Cs. A bad Ns or length, a repeated
selector and ILV 0 with Ns != 1 drew an offsetless generic FAIL from the
codec check, and an overlong length read as entropy damage. Validate's
rule: T.87 fixes the header's size (Ls = 6 + 2*Ns) and ILV 0 fixes Ns = 1,
so name the field the others contradict, and claim exactness only when
they do. Checked in order: Ns, Ls, component selectors, ILV.

- `src/decode/jpegls_scan_header.zig` holds the one check, used by the
  marker walk and by the tolerant decoder, so a skipped scan carries the
  same finding either way.
- A JPEG-LS scan whose header draws a FAIL is listed for skipping, as on
  the T.81 paths: its FAILs do not block the codec check, the decoder
  decodes past it (searching from the header's start, since a
  contradicted length cannot locate the data), and the skipped component
  is zero. When every scan is listed, the FAILs block as before.
- Oracle: the T.87 conformance stream t8c0e0.jls (three ILV 0 scans),
  with nine scan-2 header faults. Each is named at the field validate's
  table gives, and components 1 and 3 decode exactly as in the intact
  stream (tests/unit/validate_jpegls_scan_header.zig).
- Sweep (101 fixtures, 5,000 mutants): 8 reports change, all single-scan
  mutants with an invalid Ns, from an offsetless `bad_marker_length`
  ("InvalidMarker") to `sos_component_mismatch` at the Ns byte. No
  verdict changes.
- **Routing (16).** A mutated marker byte became a T.81 SOFn before the
  SOF55, so the JPEG-LS walk declines (by design, so that T.81 files route
  correctly) and the baseline decoder fails. The marker is what the file
  now claims; left alone.
- **Header damage with no decodable data (the rest).** EOI before any SOS
  after a damaged length sent the walk past the scan (10), header segments
  past the end of the data (8), unsupported or damaged SOF precision (15),
  LSE damage (4), and SOF damage. Left alone.
- **Invalid LSE thresholds (3, FAIL 121).** Decoding with parameters
  outside T.87 C.2.4.1.1 risks out-of-range samples, so these stay a stop.
