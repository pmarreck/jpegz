# Huffman table damage: rejection and naming, 2026-11-29

How jpegz handles damage to one Huffman table, measured with
corruption-reader's table-targeted profiles. Two questions:

1. Is the damaged file rejected?
2. When the table-damage evidence stops a scan (section_watch.zig,
   table_repair.zig; commits 39a3ee7, 9655dd0, 7e1466c), does the finding
   name the damaged table and byte?

## Setup

- jpegz at fedc52f (sequential, progressive and lossless decoders and the
  SOF3 walk all carry the table-damage watch).
- corruption-reader 0.9.0 at corruption_reader ac7a80b, pinned in
  `tools/coverage/flake.lock`.
- Profiles (`tools/coverage/profiles/`, provenance in its PROVENANCE.md):
  - `jpeg_huffman_byte` changes one byte of one main-image Huffman table, in
    its 16 counts or its symbols, to another value;
  - `dht_counts` damages the count bytes of a random DHT segment.
- Fixtures, all restart-coded so the watch applies: `baseline_128x128_dri4.jpg`
  (sequential, 64 intervals), `huffman_restart_64x64_rgb420_progressive_1b.jpg`
  (progressive, 64-interval luma AC scans) and
  `huffman_restart_64x64_rgb_lossless_p1_rst1.jpg` (lossless, 64 intervals).
- Master seed 0x6a7065677a, rounds 0..199 per fixture and profile.

## Rejection (`./corruption-coverage`)

| Fixture | Profile | Judged | Corrupt | Wilson 95% | Accepted |
|---|---|---:|---:|---|---:|
| sequential | jpeg_huffman_byte | 200 | 170 | 85.0% [79.4, 89.3] | 30 |
| sequential | dht_counts | 200 | 200 | 100.0% [98.1, 100.0] | 0 |
| progressive | jpeg_huffman_byte | 200 | 192 | 96.0% [92.3, 98.0] | 8 |
| progressive | dht_counts | 200 | 200 | 100.0% [98.1, 100.0] | 0 |
| lossless | jpeg_huffman_byte | 200 | 200 | 100.0% [98.1, 100.0] | 0 |
| lossless | dht_counts | 200 | 200 | 100.0% [98.1, 100.0] | 0 |
| all | all | 1,200 | 1,162 | 96.8% [95.7, 97.7] | 38 |

No crashes, timeouts or I/O errors. None of the 38 accepted cases is a
missed fault (each replayed and decoded by libjpeg-turbo's djpeg):
- 30 (all sequential) change a table entry the image's data never codes:
  djpeg's output is identical to the original's.
- 8 (all progressive) turn a code the data uses into another that still
  decodes the scan completely: djpeg decodes them without a warning, to
  different pixels. These are valid files with different content, which no
  validator can tell from the original.

## Naming (`tools/coverage/huffman_naming.lua`)

For each `jpeg_huffman_byte` case, the changed byte is found by comparison
with the original, the table holding it by a DHT walk, and the report is
classified.

| Fixture | Rounds | Stop names table and byte | Stop names the table only | Stop names another table | Rejected, no stop | Accepted |
|---|---:|---:|---:|---:|---:|---:|
| sequential | 200 | 2 | 0 | 0 | 168 | 30 |
| progressive | 200 | 3 | 0 | 0 | 189 | 8 |
| lossless | 200 | 5 | 0 | 0 | 195 | 0 |
| all | 600 | 10 | 0 | 0 | 552 | 38 |

When the evidence stops a scan, the finding was right every time: the
damaged table and the exact byte, never another table. But it stops a scan
in only 10 of 600 cases. A random byte usually changes a code the image
uses rarely, so only a few restart intervals fail. Each failing interval
then reports its own fault, and the stop threshold (more than 75% of 16
consecutive intervals, or persistence over 16 KiB) is not reached. That is
the intended behavior for the stop, which exists to end a flood of
per-interval faults, not to diagnose sparse damage.

## Second pass: swaps, first symbols, and three fixes to the search

corruption_reader 9fd3fd0 (pinned the same way, still 0.9.0) adds
`jpeg_huffman_swap` (two symbols of one table that hold different values
trade codes) and `jpeg_huffman_first_symbol` (the symbol of a table's
shortest code becomes another value). `jpeg_huffman_byte` gives the same
cases and the same 562 of 600 at that pin.

Rejection (`./corruption-coverage`, 200 rounds per fixture):

| Profile | sequential | progressive | lossless | all, Wilson 95% |
|---|---:|---:|---:|---|
| jpeg_huffman_swap | 84 | 181 | 200 | 465 of 600, 77.5% [74.0, 80.7] |
| jpeg_huffman_first_symbol | 166 | 200 | 200 | 566 of 600, 94.3% [92.2, 95.9] |

None of the 169 accepted cases is a missed fault (each replayed and decoded
by djpeg, which warned on none): 34 first-symbol and 107 sequential swaps
decode exactly like the original (the entries are not used by the data),
and 9 sequential and 19 progressive swaps decode completely, to other
pixels.

The swap profile exposed three defects in the repair search, fixed in the
same commit as this section:

1. **Two cases named the wrong table.** jpeg_huffman_swap rounds 108 and
   152 swap DC 0's categories 3 and 6 (or 3 and 4); the finding named a
   swap of AC 0's codes 0x01 and 0x02, which also decodes the 16 sampled
   failing intervals. In round 108 the true swap was never tried: swaps
   were tried only between two entries read before the first fault, and
   one of its entries is not.
2. **The first passing edit won.** Nothing compared edits that passed the
   samples. Now each is tried on all of the scan's intervals that end in an
   RST, and the one that decodes the most is named. On byte 201 of the
   sequential fixture read as 0x01 instead of 0x03, 66 edits pass the
   samples, and only the true one decodes the whole scan.
3. **On large intervals the search never ran.** The persistent stop (more
   than 75% of at least 16 intervals spanning 16 KiB) was checked first.
   With intervals of 1 KiB or more, both conditions first hold at the 16th
   interval, so the stop always won. On a 3000x2000 image (21 KiB
   intervals) with one damaged DC symbol, the finding listed four suspect
   tables. It now names byte 201 and its true value: 124 of the scan's 124
   intervals decode with that edit. The search costs about 260 ms there.
   A 40x144 noise fixture with 1.3 KiB intervals reproduces it in tests.

The whole-scan check also showed that some damage cannot be attributed.
DC 0's categories 3 and 4 trading codes, or 3 and 6, or category 3 read
as 4: in each case, trading AC 0's codes for 0x01 and 0x02 instead leaves a
file that jpegz and libjpeg-turbo both accept, to other pixels. No
validator can tell which table is damaged. The finding now lists the edit
to each table and says which one is not determined, rather than picking
one. Of the 132 single-byte damages to the sequential fixture's DC 0
symbols, 61 leave a valid file, 59 stop no scan, 9 are ambiguous this way,
and 3 are attributable to DC 0 alone.

Naming after the fixes (`huffman_naming.lua`, which now compares every
changed byte and counts the ambiguous form), the three fixtures above:

| Profile | Exact | Ambiguous, damaged table listed | Another table | No stop | Accepted |
|---|---:|---:|---:|---:|---:|
| jpeg_huffman_byte | 10 | 0 | 0 | 552 | 38 |
| jpeg_huffman_swap | 204 (was 127) | 5 | 0 (was 2) | 256 | 135 |
| jpeg_huffman_first_symbol | 79 | 0 | 0 | 487 | 34 |

Swaps named exactly rose most in progressive (0 to 11: the true swap is now
tried) and lossless (111 to 172). On the noise fixture, the exact count is
1 of 200 bytes, 50 of 200 swaps and 33 of 200 first symbols, with nothing
misnamed.

## Next step (proposed, not built)

The repair search could also run at a scan's end when several intervals
failed, without the stop. When one table edit explains the failures, it
would add the same finding (table, byte, fitting values), with nothing to
stop. Many of the 552 "rejected, no stop" cases would then name their
byte. Whether to add a finding there is a design choice, recorded in PLAN.

## Reproduce

```sh
./corruption-coverage --rounds 200 --profiles jpeg_huffman_byte,dht_counts \
  --out-dir scratch/coverage-dht \
  tests/unit/fixtures/baseline_128x128_dri4.jpg \
  tests/unit/fixtures/huffman_restart_64x64_rgb420_progressive_1b.jpg \
  tests/unit/fixtures/huffman_restart_64x64_rgb_lossless_p1_rst1.jpg

CORRUPTION_READER_PROFILES=tools/coverage/profiles \
  luajit tools/coverage/huffman_naming.lua CORRUPTION_READER JPEGZ \
  0x6a7065677a 200 jpeg_huffman_byte FIXTURE...
```

`CORRUPTION_READER` is `$(nix build ./tools/coverage --print-out-paths)/bin/corruption-reader`
and `JPEGZ` a jpegz built at fedc52f (first pass) or at the commit that
adds the second pass. `NAMING_VERBOSE=1` prints each case whose stop names
another table or byte, or several tables. One case replays alone with
`corruption-reader corrupt jpeg_huffman_byte --master 0x6a7065677a --round N -o case.jpg FIXTURE`.
