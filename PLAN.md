# PLAN

Evidence and earlier request details: [queue context](docs/plan_context/pre-canon-2026-09-24.md).
Completed history: [plan log](docs/PLAN_LOG.md).

## Priority: decode robustness on damaged input

- [ ] OWNER (2026-11-28, "yes, we want tolerant decoding to keep going. That's literally what the word tolerant means."): with lenient = true, damage inside a scan's entropy data (a code that matches no table, a refinement run past Se, coefficient overflow and the like) records its FAIL and abandons only the rest of that scan, then decoding continues, instead of returning no picture; include the files the AC refinement check (3b06625) made fail where libjpeg-turbo still decodes; strict decoding stays strict.
	- [x] Arithmetic decoders behind the Huffman paths in tolerant decoding (10 lenient-gap files): SOF10 now resyncs on damaged marker starts via nextMarker, a DAC entry naming no valid destination is recorded and ignored, and a SOF9 scan with an invalid header is skipped (zero coefficients); gap 21 to 11 with no arithmetic file left, 19 untyped residues typed (done 2026-11-29 16:10 EST; commit a0e5d21).
	- [x] Huffman faults that recorded a FAIL then gave up (10 lenient-gap files): data ending after a scan with no marker keeps the picture (sequential and progressive), an EOB run past a progressive scan's last block abandons the scan (refinements not judged), and an undefined size-0 AC symbol is 51 at its code and abandons the interval; gap 11 to 1, leaving only t3516 (unequal component sizes, owner decision below); progressive truncated_stream at data.len is no longer marked exact (done 2026-11-29 17:10 EST).
	- [ ] Sequential scans naming a table no DHT defines: evidence gathered (K.3 decodes 18 of 18 gap files, 14 cleanly, 12 pixel-identical to libjpeg-turbo); validate agrees (2026-11-29) for tolerant decoding only: 69 stays FAIL and never known_defect, its detail carries the K.3 outcome ("decodes completely with the T.81 K.3 table" or "does not decode cleanly ... first fault at byte N"), and faults inside a substituted table's data fold into that 69 rather than counting as damage; destinations 2 and 3 stay undecodable. OWNER: approve or reject, given "we don't copy faulty oracle behavior" (context: docs/plan_context/k3-fallback.md).
	- [x] Split src/decode/jpegls.zig (1,340 code lines) into coherent modules below the 500-line gate, with no behavior change, before tolerant work there. Done: jpegls_markers, jpegls_mapping, jpegls_scan and jpegls_scan_rgb split out, every file under 500 code lines; reports and tolerant outcomes over the sweep unchanged (done 2026-11-29 17:45 EST).
	- [x] Tolerant JPEG-LS decoding: 205 sweep files stop after a typed FAIL (123 jpegls_golomb_code_invalid, 82 insufficient_data); abandon to the next RST or the scan end with zero-error reconstruction (the SOF3 precedent), settle an oracle first, then triage the untyped stops (context: docs/plan_context/jpegls-tolerant.md). Done: a fault abandons only its restart interval (MED fill, resync at the next RSTm, the cycle kept); 218 more mutants decode tolerantly, reports unchanged (done 2026-11-29 18:40 EST).
	- [x] Triage the JPEG-LS tolerant stops left in the sweep: 42 InvalidMarker and 24 TruncatedStream with no finding, 15 unsupported precisions, 5 undefined mapping tables (FAIL 124: decode unmapped instead?), 3 invalid context tables; separate header damage with no decodable picture from stops that could keep one (context: docs/plan_context/jpegls-tolerant.md). Answer: mapping-table faults now decode unmapped (5 recovered); the 34 scan-header faults are all single-scan, where skipping gives only an all-zero picture (not built, worth building for ILV 0 frames); 16 route to T.81 after a marker became SOFn; the rest are header damage with nothing to decode; invalid LSE thresholds stay a stop (done 2026-11-29 19:15 EST).
	- [x] (Low priority) Tolerant JPEG-LS: skip a scan whose header is invalid (undeclared Cs, bad Ns or length) in a frame with one scan per component (ILV 0), so the other components survive, recording the finding validation's walk gives. Answer: validate ruled the codes and offsets (2026-11-29: name the field the others contradict) and approved the skip; built with one shared header check for the walk and the decoder; t8c0e0's scan-2 cases name the ruled field and decode components 1 and 3 exactly; 8 of 5,101 sweep reports change, each an offsetless generic FAIL becoming typed at Ns (context: docs/plan_context/jpegls-tolerant.md; done 2026-11-29 23:45 EST).
- [x] At the libjxlz pin move after jxli lands (9 and 10 landed in libjxlz 50fd4022; 11 awaits agreement, so bump once it lands): map details 9 jxli_syntax and 10 jxli_frame_mismatch (with MALFORMED, FAIL) and 11 jxli_after_codestream (with TRAILING_DATA, WARN, exact at the first trailing byte), as agreed with libjxlz and validate 2026-11-29. Done: pinned to libjxlz c33ee99c with details 9-11 mapped per its validationOrigin; 69 JPEG XL reports unchanged (done 2026-11-29 16:25 EST; commit f0249af).
- [x] (Later) Scan-end 51 weighted-read refinement: weigh an edit by how many clean intervals read its entries against how many failing ones do; measure on the same 21,600/3,600 sweep (tools/coverage/scan_end_sweep.bash) and send validate the table only if it reaches zero false names below floor 6 with more true names. Answer: measured; the held-out run found a false name in the shipped floor-6 rule, so a read weight (clean <= 8 x failing) now ships at floor 6 (0 false, no true loss in either run); floor 5 with the weight (0 false in 43,200, 696 vs 626 true) is offered to validate (done 2026-11-29 20:35 EST).
- [x] Scan-end 51 floor 5 with w = 8 (validate 2026-11-29: approved on condition): freeze the rule and record it and fresh seeds for both sides in the measurements doc before a third held-out run; zero false names ships floor 5 (report the closest false and true ratios over all three runs), any false name keeps floor 6 and goes to validate with the case. Answer: pre-registered in 002be62 (seeds 20261202, 0x6a70656733); the frozen candidate drew 0 false and 365 true names, so floor 5 with w = 8 ships; over three runs 0 false in 64,800 entropy-only cases and 1,061 vs 956 true; margin 7.80 largest true ratio, 9.50 smallest false (context: docs/measurements/huffman-table-damage-2026-11-29.md; done 2026-11-29 21:25 EST).
- [ ] (Low priority) Scan-end 51: a compensating two-count DHT edit (a code moved between lengths, symbol total unchanged) parses cleanly and shows only in entropy data; the repair search tries no count edits and no profile generates the case. Single count-byte damage is always caught by the DHT parse (1,200 of 1,200 dht_counts cases, 2026-11-29). Build count-shift candidates only with a real file or a profile showing the case (context: docs/measurements/huffman-table-damage-2026-11-29.md).



## Priority: dependency freshness

- [ ] At the libjxlz pin that lands the validation depth report (tiers NONE/HEADERS/BOUNDS/DECODED, 8 unchecked-part bits; approved by jpegz 2026-11-30): add an optional depth to StrictValidationResult (null when the leaf does not report it), switch exhaustively on the tier and bit enums, report indeterminate when DECODED and decode_complete disagree or an unknown bit is set, and test Exif present (bit set), a clean file (DECODED, no bits), a frame-limited multi-frame file (BOUNDS) and the same file truncated later (HEADERS).
- [x] Pin libjxlz to 826b07f1 (4e68dcd2 plus docs): its decoded-sample budget (max_decoded_samples, default 4 x max_pixels, counting samples held in reference and LF slots, jpegz's review point) bounds hostile JPEG XL headers before allocation; maps to the existing jxl_resource_limit, so no mapping change; 0 of 69 JPEG XL reports change (done 2026-11-30 01:00 EST).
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

- [ ] HOLD (mechatron-prime, 2026-11-29: no stripping or build change solely for cache publication; any reference removal must preserve semantics and have an independent control): the installed static archives (lib/libjpegz.a, lib/libjpegz-validate.a) each embed a path into the Zig compiler's lib/std, pulling Zig, glibc and coreutils into jpegz-0.0.1's runtime closure (436 MiB), and 6 debug paths naming private libjxlz source files. Do it only for its own sake, with identical test results and fixture outputs before and after plus a check that fails if the reference returns.
- [ ] Binary-cache readiness: on aarch64-darwin, pin the Zig CPU with `zigTargetFlag = if zigTarget == null then "-Dcpu=baseline" else "-Dtarget=${zigTarget}";` (flake.nix:62; Zig 0.16 baseline for aarch64 macOS is apple_m1). Today darwin builds use the build Mac's CPU. Blocked on a Mac to verify: nix build of packages and checks.aarch64-darwin.test pass and `nix derivation show` carries the flag. x86_64-linux CI outputs are already baseline (qemu64 run identical, -Dcpu=native control SIGILLs; audit reply to the orchestrator 2026-11-29).
- [ ] Add U5b progress controls and pure timestamp-injected rendering; verify rendered output with Peter and test terminal/width degradation.

## Deferred

- [ ] Consider DRI parallelism and SIMD after correctness coverage; measure pixel divergence before proposing spec-derived IDCT/color replacement.
