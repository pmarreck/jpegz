# PLAN

Evidence and earlier request details: [queue context](docs/plan_context/pre-canon-2026-09-24.md).
Completed history: [plan log](docs/PLAN_LOG.md).

## Priority: decode robustness on damaged input

- [x] Split src/decode/baseline.zig (1,127 code lines) into five modules, behavior-neutrally (done 2026-11-28 06:25 EST; commit 55162e7).
- [ ] OWNER (2026-11-28, "yes, we want tolerant decoding to keep going. That's literally what the word tolerant means."): with lenient = true, damage inside a scan's entropy data (a code that matches no table, a refinement run past Se, coefficient overflow and the like) records its FAIL and abandons only the rest of that scan, then decoding continues, instead of returning no picture; include the files the AC refinement check (3b06625) made fail where libjpeg-turbo still decodes; strict decoding stays strict.
- [ ] Implement libjpeg-turbo's block smoothing (decompress_smooth_data) for progressive frames whose low AC coefficients are not fully refined, or document why not; it is why a progressive file with scans cut out decodes differently from libjpeg-turbo (found 2026-11-28 testing 3d42569).
- [ ] Split src/facade_validation.zig (668 code lines) so the libjxlz detail work fits under the line gate: the JPEG XL code mapping and validation runner move to facade_jxl_map.zig and facade_jxl.zig, with a test block keeping their tests discovered.
- [x] Emit validate's code 78 lossless_sample_out_of_range: WARN once per scan, exact at the MCU of the first lossless sample above 2^P-1, with component, value and count; the SOF3 codec check reconstructs one MCU row at a time, the pixel decoder emits it with a sink; validate and tiffz told (done 2026-11-28 13:30 EST; commit 76b0dfd).
- [x] Use validate's code 76 scan_not_judged (INFO, exact at the SOS marker) instead of INFO unknown_marker, with a detail naming the reason; a fourth text covers a skipped scan whose components or band cannot be located (validate ruling 2026-11-28; done 2026-11-28 10:40 EST; commit d0bfbb8).
- [x] OWNER (2026-11-28, "yes to this"): tolerant decoding (lenient = true) skips a scan whose header it cannot use and keeps decoding, in progressive Huffman, progressive arithmetic and multi-scan sequential frames, with dependent refinements skipped; each skipped scan gets the validator's FAIL (shared scan_fault.zig), each dependent skip INFO 76; strict decoding stays strict (done 2026-11-28 11:35 EST; commit 3d42569).
- [x] Emit validate's code 77 adobe_color_transform_undefined: WARN exact at an Adobe APP14 ColorTransform byte outside 0..2, with the value and component count in the detail (validate ruling 2026-11-28; done 2026-11-28 12:10 EST; commit 5605b53).
- [x] Extend validation past invalid scan headers to multi-scan sequential Huffman frames: listed scans skipped in decodeImpl and walkToNextScan, coverage checks stand down after a skip, single-scan frames still block (done 2026-11-28 10:03 EST; commit 1cf69af).
- [x] Did validate assign codes for "scan not judged" and an undefined Adobe ColorTransform? Answer: yes, 76 scan_not_judged (INFO) and 77 adobe_color_transform_undefined (WARN), both exact (validate note 2026-11-28 09:30; done 2026-11-28 10:03 EST).
- [x] Validation records an invalid progressive scan header and decodes past it: the walker FAIL is non-blocking, the decoder skips that scan and the refinements that depend on it (INFO "not judged"), and everything else is judged; DHT Tc/Th range became exact FAIL 51 and history stops after an SOS length mismatch; validate told (done 2026-11-28 05:56 EST; commits 925aa1a, eb03fb8, 58822f1).
- [x] Remove the unreachable IDCT overflow flag and its emissions; plain checked i64 arithmetic with a worst-case bound test; no finding changes; about 4x faster IDCT (done 2026-11-28 06:58 EST; commit 9f73b31).
- [ ] Split build.zig (787 code lines, one 1,100-line build function) into coherent modules so it can be changed under the line gate.
- [ ] Split src/jpegz.zig (632 code lines; the commit gate advised it on eb03fb8) into coherent modules behind the same public API.

- [x] Explain the remaining pixel differences from libjpeg-turbo on damaged input: 1,652 of 1,689 comparable files match; the other 34 are the intended IDCT clamp; fixed an undetected refinement run past Se, narrow-chroma upsampling and undefined Adobe ColorTransform bytes along the way (context: docs/plan_context/damaged-input-parity-2026-11-27.md; done 2026-11-28 09:20 EST; commits 3b06625, 338ef0c, 61710c8).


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

- [ ] Carry libjxlz's finding detail (PAR2, ZERO_FILL, none) into the JXL facade finding's detail text, with an exhaustive guard on JxlValidationDetail so a new value fails to compile, and add the result's observation count (libjxlz note 2026-11-28).
- [ ] Drop brotlienc from the system-Brotli link, the c/enc sources from vendoredBrotli and the build.zig comment saying libjxlz's validator reaches the encoder; brotlidec and brotlicommon stay. Waits on the build.zig split. (The libjxlz pin is now 1d3c7b20, fef98af.)
- [ ] Add U5b progress controls and pure timestamp-injected rendering; verify rendered output with Peter and test terminal/width degradation.

## Deferred

- [ ] Consider DRI parallelism and SIMD after correctness coverage; measure pixel divergence before proposing spec-derived IDCT/color replacement.
