//! Public error vocabulary for jpegz. Single source of truth.
//!
//! Numeric values (in the comments / `enum(u32)` declarations) are
//! STABLE FOREVER — new entries APPEND, never reorder, never reuse a
//! freed value. The C header generator (`tools/gen_c_header.zig`)
//! reads this file at comptime; un-mapped Zig errors break the FFI
//! mapper at compile time. See
//! `docs/superpowers/specs/2026-05-04-jpegz-public-api-design.md` §4.

/// API-level error set returned by `decode`, `decodeStreamingRows`,
/// `jpeg2000.decode`, and the C ABI mapper. The C side gets the
/// negative-coded mirror in `jpegz_status_t`.
pub const DecodeError = error{
    NotImplemented, // C: -1
    InvalidMarker, // C: -2
    UnsupportedPrecision, // C: -3
    TruncatedStream, // C: -4
    NotRowStreamable, // C: -5
    BackendError, // C: -6
    InvalidJp2Codestream, // C: -7
    OutOfMemory, // C: -8
    CallbackAborted, // C: -9
};

/// Severity tier for `Finding`s in a `ValidationReport`. Mirrors the
/// validate project's PASS/INFO/WARN/FAIL vocabulary.
pub const Severity = enum(u8) {
    pass = 0,
    /// Notable observation; image is valid (e.g., "12-bit precision
    /// detected", "arithmetic coding used"). Surfaces info validate
    /// may want to annotate.
    info = 1,
    /// A spec violation most likely made by the writer. Whether other
    /// readers decode the file is not a criterion (owner, 2026-11-06).
    warn = 2,
    /// Cannot decode or structurally broken.
    fail = 3,
    /// Part of an admitted known defect: a producer pattern recognized as
    /// written that way, not damage. Independent of WARN and FAIL (validate
    /// ruling 2026-11-06), so it never reads as either. Appended; compare
    /// severities with `rank`, never with the numeric value.
    known_defect = 4,

    /// Report-level ordering: fail > known_defect > warn > info > pass.
    pub fn rank(self: Severity) u8 {
        return switch (self) {
            .pass => 0,
            .info => 1,
            .warn => 2,
            .known_defect => 3,
            .fail => 4,
        };
    }
};

/// JPEG storage variant detected during validation. Useful even when
/// `overall == .fail` — caller knows what was being attempted.
pub const Variant = enum(u8) {
    unknown = 0,
    baseline_huffman = 1, // SOF0
    extended_huffman = 2, // SOF1
    progressive_huffman = 3, // SOF2
    lossless_huffman = 4, // SOF3
    baseline_arithmetic = 5, // SOF9
    progressive_arithmetic = 6, // SOF10
    lossless_arithmetic = 7, // SOF11
    jpegls = 8, // SOF55 (T.87)
    jpeg2000 = 9, // JP2 / J2K
    // Appended 2026-08-06 with the JXL facade leg, so JPEG XL prints like its
    // siblings instead of falling back to the machine-shaped format name.
    jpeg_xl = 10, // ISO/IEC 18181
};

/// Symbolic codes for a `Finding` in a `ValidationReport`. The numeric
/// `enum(u32)` value is the wire format used by the C ABI; see the
/// `JPEGZ_FINDING_*` enum in the auto-generated `jpegz_errno.h`.
///
/// Append only, and only with the coordinator's approval. Each new value
/// also needs a row in `finding_provenance.zig` (a compile error otherwise);
/// then run `zig build finding-codes` to regenerate docs/FINDING_CODES.md.
pub const FindingCode = enum(u32) {
    // ── Structural (1..49) ───────────────────────────────────────
    missing_soi = 1,
    missing_eoi = 2,
    truncated_stream = 3,
    bad_marker_length = 4,
    unknown_marker = 5,
    duplicate_sof = 6,
    // libjpeg-style entropy-data exhaustion the decoder zero-pads
    // through (JWRN_HIT_MARKER / JWRN_JPEG_EOF). File is structurally
    // complete but a block could not be filled — usually emitted at
    // severity=warn by validate(...). See NEXT_STEPS.md §"Validation-
    // strictness: warns over silent tolerance".
    insufficient_data = 7,
    // libjpeg JWRN_EXTRANEOUS_DATA: "Corrupt JPEG data: N extraneous
    // bytes before marker 0xXX". The decoder skips them and resumes,
    // but the bytes are spec violations worth flagging.
    extraneous_bytes_before_marker = 8,
    // Extra 0xFF bytes in a marker prefix (T.81 §B.1.1.2: any number
    // of 0xFF bytes preceding a marker byte is legal "fill"). libjpeg
    // silently absorbs; jpegz emits warn so deviations from canonical
    // encoding are visible to strict validators.
    entropy_fill_bytes = 9,
    // `validateAny` recognized no JPEG-family signature, so no validator ran.
    // Deliberately NOT `missing_soi`: that code asserts the input was meant to
    // be a T.81 stream, which is exactly the guess the sniffer refuses to make.
    // Always paired with verdict `.indeterminate` — never `.corrupt`.
    unrecognized_container = 10,
    // validate-assigned 2026-11-29. FAIL (verdict `.corrupt`), offset null,
    // `offset_is_exact = false`, detail "no SOF marker found": an interchange
    // or abbreviated image stream reached stream end with no SOF frame header.
    // Exempts T.81 B.5 abbreviated table-specification streams (SOI, DQT/DHT/DAC,
    // EOI, no frame and no scan, such as TIFF JPEGTables tag 347).
    missing_sof = 11,

    // ── T.81 codec-specific (50..99) ─────────────────────────────
    invalid_sof_precision = 50,
    huffman_table_corrupt = 51,
    quantization_table_corrupt = 52,
    arithmetic_table_corrupt = 53,
    sof_component_count_invalid = 54,
    sos_component_mismatch = 55,
    restart_marker_missing = 56,
    restart_marker_unexpected = 57,
    dct_coefficient_overflow = 58,
    progressive_scan_invalid = 59,
    // Both APP0 JFIF and APP14 Adobe present with conflicting color-
    // space implications (JFIF implies YCbCr for 3-component; APP14
    // ColorTransform != 1 disagrees). WARN: two well-formed segments that
    // contradict each other are a writer's violation. For pixels the decoder
    // honors APP14, as libjpeg does; that choice does not set the severity.
    adobe_app14_conflicts_jfif = 60,
    // SOF declares X (width) = 0, or Y (height) = 0 with no DNL segment
    // after the first scan. T.81 §B.2.2: X must be > 0; Y = 0 defers the
    // line count to that DNL (§B.2.5), which the DCT decoders resolve
    // before sizing planes. Fires at the marker walk for every variant,
    // before the codec decode-through.
    invalid_dimensions = 61,
    // T.81 §F.1.2.3: the bits that complete a Huffman-coded segment's final
    // byte before a marker shall be 1s. This code is for pad bits that mix 0s
    // and 1s, which points to damage; all-zero padding is 63. Offset is the
    // entropy byte holding the pad bits. Arithmetic coding has no such
    // padding. Registry sign-off 2026-10-20; narrowed to mixed bits 2026-10-23.
    entropy_padding_not_ones = 62,
    // T.81 §F.1.2.3 again, for 1 to 7 pad bits that are all 0 at a Huffman
    // segment boundary followed by a marker. Encoders write this (Intel JPEG
    // Library 1.51, Olympus camera firmware), so it is an admitted known
    // defect, emitted at known_defect severity, and never stops decoding.
    // Offset is the pad byte; the detail gives the bit count. Registry
    // sign-off 2026-10-23.
    entropy_padding_zero_bits = 63,
	// Registry-approved 2026-10-28: sequential DCT SOS fields must use
	// Ss=0, Se=63 and Ah=Al=0 (T.81 B.2.3/Table B.3). Exact field location.
	sequential_scan_invalid = 64,
	// Registry-approved 2026-10-28: complete JFIF 1.01/1.02 APP0 headers
	// whose units are outside 0..2. The 1.01 extension uses IJG 6a evidence.
	jfif_metadata_invalid = 65,
	// Registry-approved 2026-10-28, initially single-component SOF0/SOF1:
	// each Hi/Vi sampling-factor nibble must be in 1..4 (T.81 Table B.2).
	// Widened 2026-11-05 at validate's request to every component of every
	// T.81 frame, and to an interleaved scan whose MCU exceeds 10 data units
	// (T.81 B.2.3), reported at the scan's Ns byte. Since 2026-11-22 (validate)
	// the factor check reports once per SOF: the first invalid factor, with
	// the frame's counts of invalid factors and components.
	sof_sampling_invalid = 66,
	// Registry-approved 2026-10-28: a complete recognized JFIF header
	// declares a future version whose metadata semantics are unchecked.
	// Emitted at known_defect for exactly 02 01 in an otherwise sound APP0,
	// FFmpeg/Libav's byte-swapped 1.02 (A2, owner admission 2026-11-06).
	jfif_version_unchecked = 67,
	// validate-approved 2026-11-06. Go's image/jpeg encoder before commit
	// 5f7bec69 (2012) wrote Ss=0, Se=0, Ah=Al=0 in its one sequential scan,
	// which covers every component; Se must be 63 (T.81 Table B.3). Owner
	// admitted it as a known defect on the documented-producer path. Exact
	// offset at the Se byte. Any other sequential SOS field violation, or the
	// same bytes in a file with more than one scan, stays 64.
	sequential_scan_zero_se = 68,
	// validate-approved 2026-11-06. Missing Huffman tables. With no DHT
	// segment anywhere in a sequential Huffman frame, the Motion-JPEG pattern
	// (libjpeg-turbo 1.4 ChangeLog): known defect when every scan decodes
	// completely with the T.81 Annex K.3 tables, FAIL otherwise, at the first
	// SOS. With DHT present, a scan naming an undefined table is FAIL at its
	// Td/Ta byte.
	huffman_tables_missing = 69,
	// validate-approved 2026-11-06. A SOF that gives two components the same ID Ci
	// (T.81 B.2.2 requires distinct IDs), at the repeated Ci byte. WARN for
	// exactly four components with IDs (1, 2, 3, 1), CMYK/YCCK writers that
	// gave K the ID 1 (libjpeg-turbo 1.2.0 ChangeLog); an interleaved scan
	// naming (1, 2, 3, 1) in order then resolves by position. FAIL otherwise.
	sof_component_id_duplicate = 70,
	// validate-approved 2026-11-06. A DHT whose code space is exactly full, so its last code
	// is the all-ones codeword T.81 Annex C reserves, with no other violation.
	// Pentax K-x and K-r, Ricoh GR and DJI FC4382 DNGs write it; owner
	// admitted it as a known defect. Decoding with the table is deterministic
	// (T.81 F.2.2.3). Exact offset: the BITS count for the full length. An
	// oversubscribed table stays 51.
	huffman_table_full_all_ones = 71,
	// validate-approved 2026-11-21. A DNL segment (T.81 B.2.5) anywhere but
	// immediately after the first scan of a frame whose SOF has Y=0, at the
	// DNL marker. Detail token: with_nonzero_y, repeated, before_first_scan or
	// after_later_scan. WARN when its NL equals the frame line count (Y when
	// nonzero, else the proper DNL's NL) or no count is declared; FAIL when
	// the two declared counts conflict. A misplaced DNL never sizes the frame.
	dnl_misplaced = 72,
	// validate-approved 2026-11-21. A differential SOF (SOF5-7, SOF13-15) with
	// no DHP before it, at the SOF marker. T.81 J.1 allows differential frames
	// only in hierarchical mode. FAIL.
	differential_frame_without_dhp = 73,
	// validate-approved 2026-11-22. FAIL: the entropy-coded decision or code
	// sequence has no valid T.81 decode at that point; first use, an
	// arithmetic AC zero run past Se. Offset: the restart interval start, or
	// the SOS without DRI (not exact).
	entropy_decode_invalid = 74,
	// validate-approved 2026-11-22. An SOS Td or Ta outside T.81 Table B.3,
	// exact at the byte; detail names the component, selector and value.
	// FAIL above 3 (no such destination); WARN for 2 or 3 in a baseline
	// frame when that table is defined. Lossless Ta other than 0 (validate,
	// 2026-11-29): WARN for 1 to 3, FAIL above 3.
	sos_table_selector_invalid = 75,
	// validate-assigned 2026-11-28. INFO, exact at a scan's SOS marker: the
	// scan was not decoded or judged because of an earlier skipped invalid
	// scan. The detail names the reason: it refines coefficients a skipped
	// scan sets, it names a Huffman table no DHT defines after the first 69,
	// or it follows a skipped scan whose extent or band is unknown (SOS
	// length not 6 + 2*Ns). Verdict class: indeterminate.
	scan_not_judged = 76,
	// validate-assigned 2026-11-28. WARN, exact at an Adobe APP14
	// ColorTransform byte outside 0, 1, 2 (Adobe TN 5116); detail names the
	// value and the component count. Decoders read any nonzero byte as the
	// encoder's transform (YCbCr for three components, YCCK for four), so
	// the stream still decodes deterministically: a writer violation.
	adobe_color_transform_undefined = 77,
	// validate-assigned 2026-11-28 (owner ruling: WARN). A lossless sample
	// whose reconstruction, modulo 2^16 (T.81 H.1.2), exceeds 2^P - 1: once
	// per scan, exact at the MCU of the first, with the component, value
	// and count. No conforming encoder writes one; decoding keeps the
	// modulo-2^16 value.
	lossless_sample_out_of_range = 78,

    // ── Lossless (T.81 §13) (100..119) ───────────────────────────
    lossless_predictor_invalid = 100,
    lossless_pointtransform_invalid = 101,

    // ── JPEG-LS (T.87) (120..139) ────────────────────────────────
    // A run segment past the end of its line (T.87 A.7); FAIL at the byte
    // holding the last bit read. Decoding stops.
    jpegls_invalid_run_mode = 120,
    // An LSE ID 1 outside T.87 C.2.4.1.1 Table C.1; FAIL at the LSE marker,
    // detail token maxval, thresholds or reset (validate, 2026-11-21).
    jpegls_context_table_invalid = 121,
    // validate-approved 2026-11-21. A limited-length Golomb code whose unary
    // prefix exceeds LIMIT - qbpp - 1 (T.87 A.5.3), so it is no codeword;
    // FAIL at the byte holding the last bit read. Decoding stops.
    jpegls_golomb_code_invalid = 122,
    // validate-approved 2026-11-22. Nonzero padding bits before a marker at
    // the end of a JPEG-LS restart interval or scan. T.87 A.1: "An
    // incomplete byte, just before a marker, is padded with zero-valued
    // bits" (unlike T.81's 1-fill, 62). FAIL at the pad byte, detail the
    // bit count.
    jpegls_padding_not_zeros = 123,
    // validate-approved 2026-11-22. FAIL: a JPEG-LS scan's Tmi names a
    // mapping table not specified by the time the scan is decoded (T.87
    // C.2.3). Offset: the SOS Tmi byte; detail: TID and scan component.
    jpegls_mapping_table_undefined = 124,
    // validate-approved 2026-11-22. WARN: Tmi nonzero with a nonzero
    // point transform Pt (T.87 C.2.3: "all Tmi shall be zero"). Offset:
    // the SOS Tmi byte.
    jpegls_mapping_with_point_transform = 125,
    // validate-approved 2026-11-22. FAIL: a malformed JPEG-LS mapping table
    // (T.87 C.2.4.1.2-3, Table C.4); detail token tid_range, wt_range,
    // length, continuation (offset: the field, or the LSE marker) or
    // entries (count not MAXVAL + 1 at the referring scan; offset: the LSE
    // marker, the SOS in the detail).
    jpegls_mapping_table_invalid = 126,
    // Proposed to validate 2026-11-22 (number pending approval). INFO: an
    // LSE ID 1 MAXVAL below 2^P - 1 scan also, or only, decodes cleanly
    // under CharLS 3.0's RANGE-from-P coding; T.87 A.2.1 derives RANGE,
    // qbpp, bpp and LIMIT from MAXVAL. Detail `also_charls` (valid; pixel
    // values depend on the decoder) or `only_charls` (unsupported). Offset:
    // the LSE marker.
    jpegls_maxval_derivation = 127,
    // validate-approved 2026-11-22. FAIL: a JPEG-LS sample whose point
    // transform output Rx * 2^Pt (T.87 4.3.2) exceeds 2^P - 1. The output
    // saturates to 2^P - 1. One per scan, at the SOS Al byte (not exact);
    // detail: component, line, column, Rx, Pt and the count.
    jpegls_point_transform_overflow = 128,
    // validate-approved 2026-11-22. FAIL: a sample-interleaved (ILV 2)
    // JPEG-LS scan over components of unequal size, which T.87 C.2.3
    // forbids and for which no decode is specified. Offset: the SOS ILV
    // byte; detail: each scan component's Hi x Vi.
    jpegls_sample_interleave_subsampled = 129,

    // ── JPEG 2000 (140..179) ─────────────────────────────────────
    jp2_invalid_signature = 140,
    jp2_invalid_codestream = 141,
    jp2_bad_progression_order = 142,
    jp2_tile_decode_failed = 143,
    jp2_codeblock_decode_failed = 144,
    // Mirrored from jp2z's registry (2026-08-01) when `jpeg2000.validate`
    // began delegating to jp2z's cleanroom walker. These are NOT new
    // numbers: Einstein already assigned them on the jp2z side (including
    // renumbering 6→146 to clear a collision with jpegz's duplicate_sof),
    // so declaring them here records an existing decision rather than
    // making one. Without them, translation degraded every unknown code to
    // `jp2_invalid_codestream` — which made a HEALTHY JP2 report an
    // invalid codestream, since jp2z's success signal
    // `jp2_packets_walked_to_end` had no jpegz equivalent.
    jp2_unsupported_marker_ignored = 145,
    jp2_invalid_siz = 146,

    // ── JPEG XL (ISO/IEC 18181) facade (180..199) ───────────────
    // Reserved by Einstein on 2026-08-05. These stable wire values mirror
    // libjxlz's strict result codes while leaving its raw code intact in the
    // facade finding. Append only; never renumber or reuse.
    jxl_invalid_signature = 180,
    jxl_truncated = 181,
    jxl_malformed = 182,
    jxl_unsupported_feature = 183,
    jxl_resource_limit = 184,
    jxl_out_of_memory = 185,
    jxl_invalid_argument = 186,
    jxl_unclassified_decoder_error = 187,
    // This BUILD has no JPEG XL validator linked in (`-Dwith-jxl=false`, used
    // where Brotli is unavailable for the target — currently mingw-w64). The
    // file was recognized as JXL and then not checked, which is
    // `.indeterminate`, never `.valid` and never `.corrupt`.
    jxl_validator_unavailable = 188,
    // Raw libjxlz code 9 cannot use the original `179 + raw` relation because
    // 188 was already assigned above. Keep this append-only continuation and
    // retain the raw leaf code separately in StrictFinding.leaf_code.
    jxl_nonzero_padding = 189,
    jxl_invalid_context_map = 190,
    jxl_invalid_ma_tree = 191,
    jxl_invalid_ans_state = 192,
    jxl_truncated_box_header = 193,
    jxl_invalid_ac_nonzero_count = 194,
    jxl_invalid_hybrid_uint_config = 195,
    jxl_invalid_histogram = 196,
	// Registry-approved 2026-10-29; raw libjxlz code 17. This does not
	// change the provider pin or complete its unresolved severity assessment.
	jxl_invalid_icc_symbol = 197,
	// validate-approved 2026-11-06; raw libjxlz code 18, FAIL class
	// (owner-chosen): an invalid modular transform.
	jxl_invalid_modular_transform = 198,
	// validate-assigned 2026-11-07; raw libjxlz code 19, at the first byte
	// after the image. libjxlz's origin sets the class: WARN, INFO for a
	// PAR2 trailer (detail par2). The JPEG XL band 180..199 is now full.
	jxl_trailing_data = 199,

    // ── Informational (severity = .info) (200..249) ──────────────
    arithmetic_coding_used = 200,
    twelve_bit_precision = 201,
    sixteen_bit_lossless = 202,
    progressive_scan_count = 203,
    embedded_thumbnail_present = 204,
    exif_metadata_present = 205,
    icc_profile_present = 206,
    jp2_uses_9x7_wavelet = 207,
    jp2_uses_5x3_wavelet = 208,
    // Added per validate handoff (2026-05-06): APPn presence flags
    // and trailing-data signal. validate's PDF / metadata pipeline
    // consumes these. See validator.zig's APPn signature scan.
    jfif_metadata_present = 209,
    xmp_metadata_present = 210,
    photoshop_irb_present = 211,
    trailing_data_after_eoi = 212,

    // ── JPEG 2000 tier-2 / packet integrity (250..299) ───────────
    // Also mirrored from jp2z (2026-08-01), same rationale as 145/146.
    // `jp2_packets_walked_to_end` is INFORMATIONAL and positive — it means
    // the walker consumed every tile-part body byte. It sits in this band
    // rather than the 200s because Einstein renumbered it 209→254 after
    // 209 collided with jpegz's `jfif_metadata_present`.
    jp2_packets_under_read = 250,
    entropy_over_read = 251,
    entropy_under_read = 252,
    coding_pass_overflow = 253,
    jp2_packets_walked_to_end = 254,
    zero_bitplane_overflow = 255,
    packed_headers_mismatch = 256,
    jp2_trailing_bytes = 257,
    segmentation_symbol_mismatch = 258,
    profile_violation = 259,
    // T.800 E.2's encoder formula is informative; the leaf reports WARN.
    reversible_exponent_mismatch = 260,
	// Mirrored from the approved leaf registry: strict FAIL / lenient WARN.
	cblk_contribution_ends_ff = 261,
	// validate-assigned 2026-11-29 for libjxlz 439bbf1b's codes 20-23, all
	// FAIL, located at the containing frame (not exact). The JXL band
	// 180-199 is full, so they follow the highest code.
	// Raw 20: a coefficient order that is not a permutation.
	jxl_invalid_coefficient_order = 262,
	// Raw 21: a patch outside the frame, or with a negative offset.
	jxl_invalid_patch = 263,
	// Raw 22: an AC strategy outside the 27 defined.
	jxl_invalid_ac_strategy = 264,
	// Raw 23: a TOC permutation whose Lehmer count or rank runs past the
	// elements left.
	jxl_invalid_toc_permutation = 265,
};
