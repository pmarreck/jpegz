# PLAN

Evidence and earlier request details: [queue context](docs/plan_context/pre-canon-2026-09-24.md).
Completed history: [plan log](docs/PLAN_LOG.md).

## Priority: decode robustness on damaged input

- [ ] OWNER (2026-11-28, "yes, we want tolerant decoding to keep going. That's literally what the word tolerant means."): with lenient = true, damage inside a scan's entropy data (a code that matches no table, a refinement run past Se, coefficient overflow and the like) records its FAIL and abandons only the rest of that scan, then decoding continues, instead of returning no picture; include the files the AC refinement check (3b06625) made fail where libjpeg-turbo still decodes; strict decoding stays strict.
	- [x] Why does lenient decoding reject the remaining lossless files libjpeg-turbo decodes? Answer: t3269, t4012 and t4254 set a nonzero SOS Ta, which no lossless scan reads; tolerant decoding now parses past it (gap 72 to 69). t3516 is subsampled lossless (1x2 luma), out of scope until the unequal-size components decision below (done 2026-11-29 03:05 EST).
	- [x] Nonzero lossless SOS Ta is finding 75 (validate 2026-11-29): WARN for 1 to 3, FAIL above 3, exact at the selector; the SOF3 codec check parses past it, so the untyped residue is gone; producer check over 1,044 real lossless streams found only Ta = 0 (context: docs/measurements/lossless-sos-ta-producers-2026-11-29.md; done 2026-11-29 03:50 EST).
	- [ ] When a decoder stops on a scan table no DHT defines, the codec check adds an untyped residue FAIL with no offset ("huffman_table_corrupt InvalidMarker"); type that stop, alongside the K.3 fallback decision below. (SOF3 done 2026-11-29: a lossless Td naming an undefined table is finding 69, FAIL at the Td byte, which blocks the codec check and its residue; validate approved.)
	- [ ] Sequential scans naming a table no DHT defines: evidence gathered (K.3 decodes 18 of 18 gap files, 14 cleanly, 12 pixel-identical to libjpeg-turbo); validate agrees (2026-11-29) for tolerant decoding only: 69 stays FAIL and never known_defect, its detail carries the K.3 outcome ("decodes completely with the T.81 K.3 table" or "does not decode cleanly ... first fault at byte N"), and faults inside a substituted table's data fold into that 69 rather than counting as damage; destinations 2 and 3 stay undecodable. OWNER: approve or reject, given "we don't copy faulty oracle behavior" (context: docs/plan_context/k3-fallback.md).
	- [x] Arithmetic (SOF9 and SOF10) tolerant decoding: a coder fault abandons the rest of its interval (or scan, without restarts) and decoding resumes after the next RST; no RST where one belongs ends the scan's data and keeps the picture; an RST after the final MCU is recorded and passed; lenient gap 69 to 40 (arithmetic 39 to 10) (done 2026-11-29 07:30 EST).
- [x] Pin tools/coverage to corruption_reader 9fd3fd0 and measure jpeg_huffman_swap and jpeg_huffman_first_symbol: 77.5% and 94.3% rejected, no survivor a missed fault; fixed three repair-search defects found on the way (swaps limited to entries read before the fault, first passing edit named without a whole-scan check, persistent stop preempting the search on 1 KiB+ intervals) and made ties across tables say the table is not determined (context: docs/measurements/huffman-table-damage-2026-11-29.md; done 2026-11-29 02:15 EST).
- [ ] Scan-end 51 repair finding: validate set the floor at 5 failed intervals (2026-11-29; at 2, 129 false names in 6,400 entropy-only cases vs 216 true in 2,400; at 5, 0 vs 180) and required one more false-side fixture with one-MCU intervals (DRI 1). Done: the DRI-1 pair gave no false names, but a uniform floor-5 sweep (21,600 cases) found 4, all one structurally invisible AC swap on the four-block fixture; NOT shipping; validate approved (2026-11-29) building "the edit may change only failing intervals" (any decoded symbol, run/size and appended bits, differing in an interval that decodes cleanly without the edit rejects it): measure floors 2 to 6 with it on and off on both sides, ship at the lowest floor with zero false names if it keeps at least about 3/4 of the true names, else report with the lost cases' profile; implementation, tests and measurement doc are uncommitted in the tree (the doc's "no false names in 12,000" line is wrong and must be rewritten). Was: approved with 51 FAIL, offset not exact, at least two failed intervals, the same whole-scan conditions; implement, then measure a false-attribution control (one- and two-byte damage confined to entropy data in two or more intervals, tables intact: how often a table edit is named) against the true-attribution gain, and ship only if the false rate is small, else report the numbers to validate. Was: run the repair search at a scan's end when several intervals failed, without stopping, and add the table finding when one edit explains them; would name the byte in many of the 552 sparse cases (context: docs/measurements/huffman-table-damage-2026-11-29.md).
- [x] Split build.zig (787 code lines, one 1,100-line build function) into coherent modules so it can be changed under the line gate. In progress in the scratch worktree: build.zig plus build_steps/ (ctx, brotli, native, generated, conformance, tests, fuzz, c_abi, checks, scratch_tools), installed artifacts byte-identical, same steps and options. (done 2026-11-29 10:00 EST; 8666c89: build.zig plus build_steps/, artifacts byte-identical)
- [ ] After the split: the JPEG-LS bit-reader module (`jpegls_bitstream`) is created at test_optimize but imported by the shipped library and validation modules too; give the library modules one at `optimize` and the test twins one at test_optimize (only local builds without -Doptimize differ today).
- [x] Split src/jpegz.zig into coherent modules behind the same public API: internal.zig (jpegz.internal) and classic_verdict.zig (validateAny's classic leg); jpegz.zig 638 to 344 code lines, no report changes (done 2026-11-29 01:05 EST; commit 808512b).



## Priority: dependency freshness

- [ ] Determine which terminal layer owns copy mode on a remote SSH session and document client-side clipboard routing; client terminal and activation shortcut requested, settings unchanged.
- [ ] Keep the non-luma-dominant sampling packet held; do not retry that research or edit the decoder for it without new direction.
- [ ] Keep the published JP2 pin and its real Nix closure hash; do not restore draft pin 54531e26 or any placeholder hash.

## Priority: Validate September 30 work order

- [ ] Reproduce and fix the non-luma-dominant sampling panic with synthetic inputs and valid sampling controls; return typed failure or support the layout without out-of-bounds access.
- [ ] Finish JP2 leaf exactness metadata and audit legacy severity-report locations; the provider cursor/anchor/extent contract is pending, so bounds alone must not imply exactness (context: docs/plan_context/validate-findings-2026-09-27-to-10-14.md).

## Priority: DHT memory safety

- [ ] Investigate Validate's full-stream false rejection; all four September 27 Huffman count vectors pass synthetic controls, but their acceptance does not establish validity of the private original.

## Priority: Canon CR2 sensor validation

- [ ] Confirm Validate's private full-container NRW/AVI replays after the tiffz re-pin without publishing originals or mutants.

## Existing ordered follow-ups

- [ ] (Low priority) Opt-in recoverability API (validate TERMINOLOGY A4): degraded only after a verified RSTn resync with exact later MCU counts, extent as MCU and byte ranges; lost for baseline with no restart intervals and no resync; unassessed otherwise; grade with a corruption campaign before claiming any value.
- [ ] HOLD row 65 jfif_metadata_invalid at FAIL until the owner rules (validate recommends FAIL and will relay).
- [ ] Complete the separate libjxlz arithmetic scaling sweep; published e1c521d contains baseline 923d3c4c unchanged (228 fixed-size rows, hash verified), and the provider has a request for published scaling evidence or a bounded sweep (context: docs/plan_context/pre-canon-2026-09-24.md).
- [ ] Finish provider qualification after source review of jp2z 0c2162b and libjxlz e1c521d; facade 197 is shipped and libjxlz CI is complete for five targets at 1a53d9d9 and d6cfb688 (prepared-artifact reuse); real-input integration and cold private-source access remain required before any pin change; the November 3 provider note (more raw-8 histogram cases now raw-16 corrupt, open container prefixes now NEED_MORE_INPUT, local five-target evidence only) joins the same review (context: docs/plan_context/validate-findings-2026-09-27-to-10-14.md).
- [ ] Verify jp2z pixel APIs and component-resolution oracles before replacing OpenJPEG; retain the T.800 edition limit and unresolved warning-class review.

## JPEG entropy and comparison coverage

- [ ] Classify the known-good corpus as a set and expand reproducible corruption-probe sweeps across JPEG-LS, JPEG 2000 and JPEG XL; JPEG-LS swept 2026-11-21 (93.0% of 1,600 on four T.87 streams; survivors all entropy) and JPEG 2000/JPEG XL swept 2026-11-22 (nine fixtures, 3,600 cases, no crash; lossless gray JXL survivors all decode in libjxl's djxl); the set-level corpus classification remains (context: docs/measurements/jp2-jxl-corruption-coverage-2026-11-22.md).
- [ ] Compare proven malformed fixtures and false rejects against prior art; report demonstrated detection, hypothetical detectability and valid changes separately. Blocked 2026-11-23: rerunning jpeg-fragments (docs/measurements/jpeg-probe-2026-09-11.md) builds with Maven-downloaded jars, and downloaded binaries are not run without owner approval or a Nix-pinned build.
- [ ] Confirm consumer promotion through tiffz.jpegz and rerun the private full-PDF experiment without publishing originals or mutants (context: docs/plan_context/pre-canon-2026-09-24.md).

## JPEG-LS conformance

- [ ] Owner decision: admit CharLS 3.0's RANGE-from-P coding of LSE MAXVAL < 2^P-1 (127 only_charls) as known_defect now, keep it unsupported until real-world files appear, or admit after checking CharLS 2.x and the latest release; validate queued it and recommends the version check if cheap (context: docs/plan_context/jpegls-t87-rulings-2026-11-22.md).
- [ ] Owner decision: how the JPEG-LS decode API (and subsampled SOF3 lossless, e.g. mutant t3516, which libjpeg-turbo decodes) should return components of unequal size (t8sse0/3): keep NotImplemented (validation and jpegls_cleanroom_decode_planes already work), upsample to full size by replication, or expose planes through the public API (context: docs/plan_context/jpegls-t87-rulings-2026-11-22.md).

## Build and CLI

- [x] libjxlz pin move (crash fix) APPROVED: the owner told validate "I always approve of all pin moves" (relayed 2026-11-29 09:36, a standing approval for pin moves); rebased onto yolo as a1e7a43 and 2d05c7b, landing after ./test. Was: approve the libjxlz pin move to its head ded591ef. At the current pin 1d3c7b20, jpegz (and validate through it) aborts with exit 134, "panic: integer overflow", on a crafted 59-byte JPEG XL stream (libjxlz's reproducer, SHA-256 d57c0f7d...efb00); libjxlz 0c467d06 fixes it, and validate asks for the bump. The last bump, fef98af, was approved for that bump only. Prepared and tested (./test green) on local branch prep/libjxlz-ded591ef (4ae2710 the bump, codes and origin rule; fdc399f the detail text and observation count; on deae248): on approval, rebase onto yolo if it moved, rerun ./test, fast-forward and push. libjxlz head is now 3eda4e06 (decoded-pixel fixes only since ded591ef, no verdict or header change); take the head at merge time if the owner prefers. Also settled: validate assigned jxl_invalid_coefficient_order 262, jxl_invalid_patch 263, jxl_invalid_ac_strategy 264 and jxl_invalid_toc_permutation 265 for libjxlz codes 20-23 (all FAIL, frame-located, not exact) and approved the (code, detail) origin check below (validate 2026-11-29). (done 2026-11-29 10:17 EST; aa8a237 and ce95b4b on yolo, validate told)
- [x] At the libjxlz bump (now to head ded591ef, past the 0c467d06 crash fix; no codes changed after 439bbf1b): add the 59-byte reproducer as a regression fixture (verdict corrupt, no abort); map codes 20-23 to jpegz 262-265; and mapJxlFindingWithOrigin checks the (code, detail) pair, not the code alone, through an exhaustive switch on JxlValidationDetail: code 2 truncated is WARN with CODESTREAM_BOX_OVERRUN (3), and code 3 malformed WARN with JXLP_OUT_OF_ORDER (4), which stays beside a later codestream FAIL (approved by jpegz, landed in c1fd05a3); the origin-rule test fails until this lands. (done 2026-11-29 10:17 EST; aa8a237)
- [x] (Done on prep/libjxlz-ded591ef, fdc399f; lands with the bump.) Carry libjxlz's finding detail (PAR2, ZERO_FILL, CODESTREAM_BOX_OVERRUN, none) into the JXL facade finding's detail text, with an exhaustive guard on JxlValidationDetail so a new value fails to compile, and add the result's observation count (libjxlz note 2026-11-28). (done 2026-11-29 10:17 EST; ce95b4b)
- [x] Tighten the 59-byte JXL reproducer test to pin its finding, invalid_ans_state at byte 7 (libjxlz 2026-11-29: its palette header is legal, so NOT finding 18), not only the corrupt verdict. (done 2026-11-29 11:00 EST; 70ec17e)
- [ ] Drop brotlienc from the system-Brotli link, the c/enc sources from vendoredBrotli and the build.zig comment saying libjxlz's validator reaches the encoder; brotlidec and brotlicommon stay. Waits on the build.zig split. (The libjxlz pin is now 1d3c7b20, fef98af.)
- [ ] Add U5b progress controls and pure timestamp-injected rendering; verify rendered output with Peter and test terminal/width degradation.

## Deferred

- [ ] Consider DRI parallelism and SIMD after correctness coverage; measure pixel divergence before proposing spec-derived IDCT/color replacement.
