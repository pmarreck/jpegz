# K.3 tables for a scan naming an undefined table: evidence, 2026-11-29

## The question

A sequential Huffman scan names a DC or AC table that no DHT defines,
while other DHT segments exist. Validation already reports this as finding
69, FAIL, at the Td/Ta byte (validate, 2026-11-06). The open question is
tolerant decoding. jpegz's decoders stop at the scan, which the codec
check then reports only as the untyped residue "huffman_table_corrupt
InvalidMarker". libjpeg-turbo instead fills the missing table with the
T.81 Annex K.3 one (for destinations 0 and 1, which K.3 defines) and keeps
decoding.

Should tolerant decoding substitute K.3 as well, or report the scan as not
decodable? (The no-DHT-at-all Motion-JPEG case is settled: the decoders
install K.3, and validation grades it known_defect when every scan then
decodes completely.)

## Evidence

The lenient-decode gap (files that libjpeg-turbo decodes but jpegz's
tolerant decode rejects) holds 40 files at jpegz c9442f7. 29 of them fail
with InvalidMarker and no finding. 18 of those 29 end in that residue,
mostly because a damaged marker start (`bad_marker_length`) cost the file
its DHT segment.

An experiment build (not committed) filled any undefined destination 0 or
1 with its K.3 table, in tolerant decoding only. On those 18 files:
- All 18 decode.
- 14 decode with no entropy fault. Their only finding is the WARN for the
  bytes the damaged marker left.
- 12 match libjpeg-turbo's output pixel for pixel.
- 6 differ, in 21 to 163 samples. Four of them have one entropy fault
  after the substitution (other damage in the same file); two differ in
  how a truncated scan ends (`insufficient_data`).

Why K.3 fits so often: cjpeg and many cameras write exactly the K.3 tables
by default, so a lost DHT very often held them. Where it did not, the scan
does not decode cleanly with K.3, and that shows as faults.

## Proposal (not built; validate and owner to decide)

1. Tolerant decoding fills an undefined destination 0 or 1 with its K.3
   table, as libjpeg-turbo does, and records that it did. A destination of
   2 or 3 has no K.3 table and stays not decodable.
2. Validation keeps 69 FAIL at the Td/Ta byte. The codec check then decodes
   the scan, so the residue disappears, and any faults the substitution
   leads to are reported typed. A clean decode is evidence that the lost
   table was K.3, and the transparency of the finding text keeps it honest,
   for example: "scan names DC table 1, which no DHT segment defines; it
   decodes completely with the T.81 K.3 table".
3. No change to strict decoding.

The owner's rules bear on both sides:
- For it: "If it is possible to record an error and try to parse past it,
  I think we should. The more information about a file, the better."
- Against copying blindly: "We don't copy faulty oracle behavior." The
  substitution here is verified (clean decode or typed faults) and
  recorded, not silent.

## Validate's position (2026-11-29, pending the owner)

Agree, for tolerant decoding only. The fill changes no severity: 69 stays
FAIL at the Td/Ta byte, and never takes the known_defect grade on this path,
which belongs only to the full no-DHT sequential signature. What the fill
buys is reach: damage after the missing table gets reported typed instead
of hiding behind the residue.

The 69 detail carries the outcome:
- "decodes completely with the T.81 K.3 table": 69 alone for that scan;
- "does not decode cleanly with the T.81 K.3 table (first fault at byte
  N)": still one 69, with no separate 51, 74 or overflow records from data
  decoded under the substituted table. A fault under a guessed table is
  evidence against the guess, not independent damage. When a fault cannot
  be attributed to the substituted table rather than a defined one,
  attribute it to the substitution.

Other scans, and components whose tables a DHT did define, report their
own findings as usual. Destinations 2 and 3 stay undecodable. Strict
decoding is unchanged.

Still to check when implementing: in the four evidence files with an
entropy fault, does each fault fall in a substituted table's data?

## Update, 2026-11-29 afternoon: the scan is skipped, not stopped

Independently of this decision, tolerant sequential decoding no longer
stops at such a scan. It skips the scan, whose blocks stay zero, and
decodes the scans around it. The first such scan is 69 at its Td/Ta byte,
and any later one is not judged (INFO). Validation's codec check skips
the scan too, so the untyped residue is gone: 42 reports over the mutant
sweep lose it, with no verdict changes. A frame whose every scan was
skipped decodes to its zero coefficients.

On the lenient-decode gap this moves the 19 formerly stopping files to
"decodes" (40 down to 21). Their skipped scans are zero, though, so their
pixels still differ from libjpeg-turbo's, which fills destination 0 or 1
with K.3. Adopting the proposal above would replace the skip with the
K.3 substitution for destinations 0 and 1. Destinations 2 and 3 stay
skipped either way.
