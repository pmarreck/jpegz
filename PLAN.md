# PLAN

Evidence and earlier request details: [queue context](docs/plan_context/pre-canon-2026-09-24.md).
Completed history: [plan log](docs/PLAN_LOG.md).

## Priority: decode robustness on damaged input

- [ ] OWNER (2026-11-28, "yes, we want tolerant decoding to keep going. That's literally what the word tolerant means."): with lenient = true, damage inside a scan's entropy data (a code that matches no table, a refinement run past Se, coefficient overflow and the like) records its FAIL and abandons only the rest of that scan, then decoding continues, instead of returning no picture; include the files the AC refinement check (3b06625) made fail where libjpeg-turbo still decodes; strict decoding stays strict.
	- [x] Sequential Huffman: an in-scan fault abandons only its restart interval and decoding resumes at the next RST; scan-end boundary faults are recorded and decoding moves to the next marker; whole bytes after zero padding are FAIL 8 (done 2026-11-28 14:31 EST; commit 9b0df1a).
	- [x] Progressive Huffman: the same, and a band an abandoned interval leaves incomplete makes later refinements of it not judged (INFO 76, a fifth detail text) (done 2026-11-28 15:40 EST; commit ee9d22c).
	- [x] OWNER ("Use a heuristic, with evidence"; "Be smart" about telling DC damage from AC damage): a scan stops only on evidence of a damaged Huffman table, either a repair search finding one table edit that makes the sampled failing intervals decode cleanly (names the table, byte and fitting values) or more than 75% failures over at least 16 intervals and 16 KiB; a burst over many small intervals stops nothing (done 2026-11-28 16:46 EST; commit 39a3ee7).
	- [x] Lossless (SOF3) pixel decoder: abandon a damaged restart interval and resume at the next, with the repair search for its DC-class tables; a boundary with data left before the expected RST moves to it instead of misreading the rest of the scan one RST behind (done 2026-11-28 17:51 EST; commit 9655dd0).
	- [x] Sequential and progressive restart boundaries: data left before the expected RST belongs to the interval, so move to that marker (shared restart_resync.zig, also after accepted pad bits; whole bytes after zero padding are FAIL 8); 21 false restart findings leave 9 damaged files' reports, the one real RST defect stays (done 2026-11-28 18:58 EST; commit 054f14e).
	- [x] SOF3 validator (lossless_walk.zig): record each fault and continue at the next RST like the decoders, with the expected-RST lookahead and the table-damage watch; RST resync in all four walkers keeps its own count and takes a damaged marker number when the next marker continues the count; one damaged RST number is one exact 57 in every format; validate told (done 2026-11-28 20:15 EST; commit 7e1466c).
	- [ ] A missing RST whose next interval's bytes follow valid padding is reported as FAIL 8 (the bytes skipped as extraneous) plus 57: report 56 and read the bytes as the next interval, rewinding prefetched whole bytes; FAIL 8 only when the expected RST follows the bytes (sequential, progressive, SOF3 walk; t2137, t2280, t2690, t3020 change).
	- [ ] A non-RST marker where an RST belongs ends the scan's data: the sequential, progressive and lossless decoders fail the tolerant decode there; record 56 and keep the picture with the remaining intervals abandoned, as the SOF3 walk does since 7e1466c.
	- [ ] Look into the 7 lossless files that lenient decoding rejects at a header while libjpeg-turbo decodes them (InvalidMarker, no finding recorded).
	- [ ] Sequential scans naming a table no DHT defines: decide with evidence whether lenient decoding may substitute the T.81 K.3 tables as libjpeg-turbo does, or reports the scan as not decodable.
	- [ ] Progressive arithmetic: resume at the next RST after damage inside a scan.
	- [x] Which codes for the tolerant-decoding findings? Answer: validate (2026-11-28 16:48): the fifth 76 text stays separate; hypothesized table damage stays FAIL 51 huffman_table_corrupt, not exact, for the repair finding and the persistence fallback alike, with no new code; whole bytes after zero padding are FAIL 8 (done 2026-11-28 16:55 EST).
- [x] Should jpegz implement libjpeg-turbo's block smoothing (decompress_smooth_data) for progressive frames whose low AC coefficients are not fully refined? Answer: No (owner, 2026-11-28): it estimates missing detail for appearance, which "does NOT aid validity checking", so jpegz follows the file and its pixels keep differing from libjpeg-turbo's on such files; validate told (done 2026-11-28 16:50 EST).
- [x] Split src/facade_validation.zig (668 code lines) so the libjxlz detail work fits under the line gate: the JPEG XL code mapping and validation runner move to facade_jxl_map.zig and facade_jxl.zig, with a test block keeping their tests discovered (done 2026-11-28 13:50 EST; commit 0e38abf).
- [ ] Run a ./corruption-coverage campaign with corruption_reader's dht_counts profile (tools/coverage/profiles/dht_counts.json) to measure how often the table-damage finding names the damaged table; record it under docs/measurements/.
- [ ] When corruption_reader ships WebAssembly corruption zones (owner's choice of design), adopt its Huffman-table module for symbol-level DHT damage and add it to the campaign above.
- [x] Emit validate's code 78 lossless_sample_out_of_range: WARN once per scan, exact at the MCU of the first lossless sample above 2^P-1, with component, value and count; the SOF3 codec check reconstructs one MCU row at a time, the pixel decoder emits it with a sink; validate and tiffz told (done 2026-11-28 13:30 EST; commit 76b0dfd).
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

- [ ] At the next libjxlz bump: map codes 20 invalid_coefficient_order, 21 invalid_patch and 22 invalid_ac_strategy (FAIL, approved by jpegz 2026-11-28 20:20; validate assigns the jpegz codes) once landed.
- [ ] At the libjxlz bump to c1fd05a3 (carries both details): mapJxlFindingWithOrigin checks the (code, detail) pair, not the code alone, through an exhaustive switch on JxlValidationDetail: code 2 truncated is WARN with CODESTREAM_BOX_OVERRUN (3), and code 3 malformed WARN with JXLP_OUT_OF_ORDER (4), which stays beside a later codestream FAIL (approved by jpegz, landed in c1fd05a3); the origin-rule test fails until this lands.
- [ ] Carry libjxlz's finding detail (PAR2, ZERO_FILL, CODESTREAM_BOX_OVERRUN, none) into the JXL facade finding's detail text, with an exhaustive guard on JxlValidationDetail so a new value fails to compile, and add the result's observation count (libjxlz note 2026-11-28).
- [ ] Drop brotlienc from the system-Brotli link, the c/enc sources from vendoredBrotli and the build.zig comment saying libjxlz's validator reaches the encoder; brotlidec and brotlicommon stay. Waits on the build.zig split. (The libjxlz pin is now 1d3c7b20, fef98af.)
- [ ] Add U5b progress controls and pure timestamp-injected rendering; verify rendered output with Peter and test terminal/width degradation.

## Deferred

- [ ] Consider DRI parallelism and SIMD after correctness coverage; measure pixel divergence before proposing spec-derived IDCT/color replacement.
