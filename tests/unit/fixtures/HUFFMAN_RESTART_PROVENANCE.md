# Huffman-coded restart fixtures

A progressive Huffman JPEG (T.81 Annex G) with a restart interval of one MCU,
written on 2026-11-22 by libjpeg-turbo 3.2.1 `cjpeg -progressive -restart 1B`
at the default quality. Rerunning the same command reproduces it byte for
byte. Each restart interval is one MCU (one block in a single-component
scan), so the file has many consecutive RSTn markers. `djpeg` decodes it
without warnings.

Source: the 32x32 binary PPM (maxval 255) of ARITH_RESTART_PROVENANCE.md,
sample (x, y) = (8x mod 256, 8y mod 256, 3xy mod 256).

| Fixture | Extra cjpeg options | Restart intervals | Bytes | SHA-256 |
|---|---|---|---|---|
| `huffman_restart_32x32_rgb420_progressive_1b.jpg` | `-progressive` | 4 per interleaved DC scan, 16 or 4 per component AC scan | 991 | `b2399463e7064420028e64a48b0f0e505c0076dfdea87da44fc3c4eb117991f1` |

The 64x64 fixture (2026-11-28) gives the luma AC scans 64 restart
intervals, more than the 16 that tolerant decoding judges together before
it hypothesizes a damaged Huffman table. Same command and encoder, from a
64x64 binary PPM (maxval 255) with sample (x, y) = (4x mod 256, 4y mod
256, 3xy mod 256).

| Fixture | Extra cjpeg options | Restart intervals | Bytes | SHA-256 |
|---|---|---|---|---|
| `huffman_restart_64x64_rgb420_progressive_1b.jpg` | `-progressive` | 16 per interleaved DC scan, 64 or 16 per component AC scan | 2266 | `111c0e38dfae200e8454bf2ebac69bfb2163ff46601eb6f5d400470b0184be99` |

The lossless fixture (2026-11-28) does the same for SOF3: `cjpeg -lossless 1
-restart 1` (predictor 1, a restart every MCU row, so 64 intervals) from the
same 64x64 PPM, same encoder. It codes all three components with one DC
table, and `djpeg` decodes it without warnings.

| Fixture | Extra cjpeg options | Restart intervals | Bytes | SHA-256 |
|---|---|---|---|---|
| `huffman_restart_64x64_rgb_lossless_p1_rst1.jpg` | `-lossless 1 -restart 1` | 64 | 8898 | `3ce86ff67a2eb4c5d25f74bee5363fa5bb79dd0ff8ef86d119b9be09a6b6767f` |

The noise fixture (2026-11-29) has restart intervals of more than 1 KiB, so
16 of them span the 16 KiB after which persistent failures stop a scan
without a repair: the case where the repair search must still run first.
Command: `cjpeg -quality 100 -sample 1x1 -restart 1` (4:4:4, a restart
every MCU row, so 18 intervals of 1299 to 1334 bytes), same encoder, from a
40x144 binary PPM (maxval 255) of pseudorandom samples: in raster order R,
G, B, each sample is floor(s / 65536) mod 256 for the next s of
s = (1103515245 s + 12345) mod 2^31, starting from s = 1 (PPM SHA-256
`c62f93929d164c3f10e4c8a8162b1bee1a8b8ca81d8d82b9e5503a1160f1f53e`).
`djpeg` decodes it without warnings.

| Fixture | Extra cjpeg options | Restart intervals | Bytes | SHA-256 |
|---|---|---|---|---|
| `huffman_restart_40x144_rgb444_q100_noise.jpg` | `-quality 100 -sample 1x1 -restart 1` | 18 | 24313 | `090a32ed02b05712bb07bd1abc7c4d77295d24bb32d4c49575b3c24d2040fdb0` |

The two baseline fixtures with one-MCU restart intervals (2026-11-29) are
the shortest-interval case for the false-attribution control of the
scan-end table finding (docs/measurements/huffman-table-damage-2026-11-29.md).
Same encoder (libjpeg-turbo 3.2.1 `cjpeg`, default quality) and the same
64x64 binary PPM as the progressive 64x64 fixture, sample (x, y) = (4x mod
256, 4y mod 256, 3xy mod 256) (PPM SHA-256
`6ba2f1a1654bddf0754ab33e2ae538ff14e1f204203bf7dfaba5a6538099037f`).
Rerunning each command reproduces the file byte for byte, and `djpeg`
decodes both without warnings.

| Fixture | Extra cjpeg options | Restart intervals | Bytes | SHA-256 |
|---|---|---|---|---|
| `huffman_restart_64x64_gray_1b.jpg` | `-grayscale -restart 1B` | 64 (one block each) | 1257 | `6ae59cb53d35ba9c7fda3e6a551e7bc0bc0d5b34917a15fb2ac78d946a37201e` |
| `huffman_restart_64x64_rgb420_1b.jpg` | `-restart 1B` | 16 (one 4:2:0 MCU, six blocks, each) | 1659 | `542e9234bd2c30ab61522e3d9496c1d8715c2085b4a8135353496500d97aac78` |
