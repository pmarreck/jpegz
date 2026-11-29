# PLAN

Evidence and earlier request details: [queue context](docs/plan_context/pre-canon-2026-09-24.md).
Completed history: [plan log](docs/PLAN_LOG.md).

## Priority: decode robustness on damaged input

- [ ] OWNER (2026-11-28, "yes, we want tolerant decoding to keep going. That's literally what the word tolerant means."): with lenient = true, damage inside a scan's entropy data (a code that matches no table, a refinement run past Se, coefficient overflow and the like) records its FAIL and abandons only the rest of that scan, then decoding continues, instead of returning no picture; include the files the AC refinement check (3b06625) made fail where libjpeg-turbo still decodes; strict decoding stays strict.
	- [x] Progressive Huffman: the same, and a band an abandoned interval leaves incomplete makes later refinements of it not judged (INFO 76, a fifth detail text) (done 2026-11-28 15:40 EST; commit ee9d22c).
	- [x] OWNER ("Use a heuristic, with evidence"; "Be smart" about telling DC damage from AC damage): a scan stops only on evidence of a damaged Huffman table, either a repair search finding one table edit that makes the sampled failing intervals decode cleanly (names the table, byte and fitting values) or more than 75% failures over at least 16 intervals and 16 KiB; a burst over many small intervals stops nothing (done 2026-11-28 16:46 EST; commit 39a3ee7).
	- [x] Lossless (SOF3) pixel decoder: abandon a damaged restart interval and resume at the next, with the repair search for its DC-class tables; a boundary with data left before the expected RST moves to it instead of misreading the rest of the scan one RST behind (done 2026-11-28 17:51 EST; commit 9655dd0).
	- [x] Sequential and progressive restart boundaries: data left before the expected RST belongs to the interval, so move to that marker (shared restart_resync.zig, also after accepted pad bits; whole bytes after zero padding are FAIL 8); 21 false restart findings leave 9 damaged files' reports, the one real RST defect stays (done 2026-11-28 18:58 EST; commit 054f14e).
	- [x] SOF3 validator (lossless_walk.zig): record each fault and continue at the next RST like the decoders, with the expected-RST lookahead and the table-damage watch; RST resync in all four walkers keeps its own count and takes a damaged marker number when the next marker continues the count; one damaged RST number is one exact 57 in every format; validate told (done 2026-11-28 20:15 EST; commit 7e1466c).
	- [x] A missing RST whose next interval's bytes follow valid padding was FAIL 8 (the bytes skipped as extraneous) plus 57: now 56 where it belongs and the bytes read as the next interval, with FAIL 8 only when the expected RST follows them, in all four walkers; 15 damaged files' reports change (done 2026-11-28 21:00 EST; commit 818af17).
	- [x] Does validate accept a missing RST as 56 with its bytes read (818af17 revises their 2026-11-22 junk-RST ruling, FAIL 8 then 57)? Answer: Yes (validate 2026-11-28): keep 818af17; FAIL 8 only when the expected RST follows the bytes, otherwise 56 exact at the first byte after the padding; recorded in their finding_code_registry.md (done 2026-11-28 21:10 EST).
	- [ ] A non-RST marker where an RST belongs ends the scan's data: the sequential, progressive and lossless decoders fail the tolerant decode there; record 56 and keep the picture with the remaining intervals abandoned, as the SOF3 walk does since 7e1466c.
	- [ ] Look into the 7 lossless files that lenient decoding rejects at a header while libjpeg-turbo decodes them (InvalidMarker, no finding recorded).
	- [x] Validation parses past a damaged marker start: bad_marker_length is recorded and the walk resumes at the next marker, passing the RSTs of orphaned entropy data (shared segment.skipExtraneous in four decoders); 229 damaged files gain findings, no verdict changes; validate told (done 2026-11-28 23:00 EST; commit 86f21e7).
	- [ ] When a decoder stops on a scan table no DHT defines, the codec check adds an untyped residue FAIL with no offset ("huffman_table_corrupt InvalidMarker"); type that stop, alongside the K.3 fallback decision below.
	- [ ] Sequential scans naming a table no DHT defines: decide with evidence whether lenient decoding may substitute the T.81 K.3 tables as libjpeg-turbo does, or reports the scan as not decodable.
	- [ ] Progressive arithmetic: resume at the next RST after damage inside a scan.
	- [x] Which codes for the tolerant-decoding findings? Answer: validate (2026-11-28 16:48): the fifth 76 text stays separate; hypothesized table damage stays FAIL 51 huffman_table_corrupt, not exact, for the repair finding and the persistence fallback alike, with no new code; whole bytes after zero padding are FAIL 8 (done 2026-11-28 16:55 EST).
- [x] Should jpegz implement libjpeg-turbo's block smoothing (decompress_smooth_data) for progressive frames whose low AC coefficients are not fully refined? Answer: No (owner, 2026-11-28): it estimates missing detail for appearance, which "does NOT aid validity checking", so jpegz follows the file and its pixels keep differing from libjpeg-turbo's on such files; validate told (done 2026-11-28 16:50 EST).
- [ ] Run a ./corruption-coverage campaign with corruption_reader's dht_counts profile (tools/coverage/profiles/dht_counts.json) to measure how often the table-damage finding names the damaged table; record it under docs/measurements/.
- [ ] When corruption_reader ships WebAssembly corruption zones (owner's choice of design), adopt its Huffman-table module for symbol-level DHT damage and add it to the campaign above.
- [ ] Split build.zig (787 code lines, one 1,100-line build function) into coherent modules so it can be changed under the line gate.
- [ ] Split src/jpegz.zig (632 code lines; the commit gate advised it on eb03fb8) into coherent modules behind the same public API.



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
- [ ] Owner decision: how the JPEG-LS decode API should return components of unequal size (t8sse0/3): keep NotImplemented (validation and jpegls_cleanroom_decode_planes already work), upsample to full size by replication, or expose planes through the public API (context: docs/plan_context/jpegls-t87-rulings-2026-11-22.md).

## Build and CLI

- [ ] At the libjxlz bump to 439bbf1b (carries all of 2026-11-28's additions): map codes 20 invalid_coefficient_order, 21 invalid_patch, 22 invalid_ac_strategy and 23 invalid_toc_permutation, all FAIL (validate assigns the jpegz codes); and mapJxlFindingWithOrigin checks the (code, detail) pair, not the code alone, through an exhaustive switch on JxlValidationDetail: code 2 truncated is WARN with CODESTREAM_BOX_OVERRUN (3), and code 3 malformed WARN with JXLP_OUT_OF_ORDER (4), which stays beside a later codestream FAIL (approved by jpegz, landed in c1fd05a3); the origin-rule test fails until this lands.
- [ ] Carry libjxlz's finding detail (PAR2, ZERO_FILL, CODESTREAM_BOX_OVERRUN, none) into the JXL facade finding's detail text, with an exhaustive guard on JxlValidationDetail so a new value fails to compile, and add the result's observation count (libjxlz note 2026-11-28).
- [ ] Drop brotlienc from the system-Brotli link, the c/enc sources from vendoredBrotli and the build.zig comment saying libjxlz's validator reaches the encoder; brotlidec and brotlicommon stay. Waits on the build.zig split. (The libjxlz pin is now 1d3c7b20, fef98af.)
- [ ] Add U5b progress controls and pure timestamp-injected rendering; verify rendered output with Peter and test terminal/width degradation.

## Deferred

- [ ] Consider DRI parallelism and SIMD after correctness coverage; measure pixel divergence before proposing spec-derived IDCT/color replacement.
