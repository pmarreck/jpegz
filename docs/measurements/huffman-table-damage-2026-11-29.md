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
and `JPEGZ` a jpegz built at fedc52f. One case replays alone with
`corruption-reader corrupt jpeg_huffman_byte --master 0x6a7065677a --round N -o case.jpg FIXTURE`.
