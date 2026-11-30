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

## Third pass: naming sparse damage at the scan's end

Validate approved the next step (2026-11-29): at the end of a scan that
no stop ended, run the same repair search over the whole scan, and when
one edit explains the failures, add the same finding (51 FAIL, offset not
exact) with nothing stopped. Its detail begins "N of the scan's M restart
intervals that end in an RST did not decode correctly, and one edit to
canonical Huffman table ...". The edit must hold over the whole scan:
with it, every interval that ends in an RST decodes cleanly, the failing
ones and the rest. (A first build lacked that condition and named edits
under which, for example, only 34 of 63 intervals stayed clean.)

Before it shipped, validate asked for a false-attribution control.
`tools/coverage/entropy_false_attribution.lua` damages entropy-coded data
only, with the tables intact: each case changes 1 or 2 bytes (BURST) in
each of K intervals of one scan, never making or following an 0xFF. Any
table the finding then names was never damaged. The true side is
`huffman_naming.lua` over the three table profiles, as above. Two
fixtures with the shortest intervals possible, one MCU each, were added
for it: `huffman_restart_64x64_gray_1b.jpg` (64 one-block intervals of
about 15 bytes) and `huffman_restart_64x64_rgb420_1b.jpg` (16 six-block
intervals); provenance in tests/unit/fixtures/HUFFMAN_RESTART_PROVENANCE.md.

### How many failed intervals before a table is named

The final sweep covers six fixtures (the four above and the two DRI-1
ones). The false side runs K = 2 to 10 and BURST 1 and 2, 200 cases each:
21,600 entropy-only cases. The true side runs the three profiles, 200
cases each: 3,600 table-damage cases. A name is counted by the number N
of the scan's intervals that failed, so a floor F counts the names with
N >= F. Every count reproduced exactly on a rerun.

| floor | false names | true exact names |
|---|---|---|
| 2 | 289 | 472 |
| 3 | 58 | 420 |
| 4 | 10 | 379 |
| 5 | 4 | 356 |
| 6 | 0 | 320 |

**The floor is 6** (validate, 2026-11-29). By the rule of three, zero
false names in 21,600 cases bounds the false rate on this population
below about 1 in 7,200 at 95% confidence. No true-side name pointed at the
wrong table or byte at any floor.

The record of how the floor got there, because each step corrected the
last:
- On the four original fixtures alone, with K = 2, 3, 4 and 6, the false
  names were 129, 33, 1 and 0 at floors 2 to 5. All 129 were on
  `baseline_128x128_dri4.jpg`. A floor of 5 looked clean.
- The DRI-1 pair, damaged in 2 to 10 intervals at floor 5, gave no false
  names in 5,600 cases.
- The uniform sweep above then found 4 false names at floor 5, all on
  the four-block fixture with exactly 5 failed intervals, at K values the
  first runs had not tried there. All four were one edit: swapping AC 0's
  symbols 0x01 and 0x02. Applied to the clean file, that swap leaves it
  structurally valid (jpegz reports it valid), yet djpeg's pixels differ.
  The Huffman parse resynchronizes after each misread, so every interval
  still ends cleanly at its RST. Five short damaged intervals that fail
  under the true table resync to a clean end under the swapped one.

### A criterion tried and set aside: the edit may change only failing intervals

Since clean structure cannot refute such an edit, we tried letting the
clean intervals refute it. The rule: an edit is rejected if any decoded
symbol differs in an interval that decodes cleanly with the file's tables.
This is equivalent to rejecting an edit to a table entry such an interval
reads, since up to that first read the decode is identical. Same sweep:

| floor | false names, criterion on | true exact names, criterion on |
|---|---|---|
| 2 | 104 | 201 |
| 3 | 10 | 186 |
| 4 | 0 | 175 |
| 5 | 0 | 171 |
| 6 | 0 | 159 |

The criterion reaches zero false names one floor lower, but there it keeps
175 of the 379 true names the floor alone keeps. It loses 205 at floor 4:
- by profile: swap 157, first symbol 40, byte 8;
- by fixture (lost of named): gray DRI-1 74 of 75, 4:2:0 DRI-1 59 of
  119, progressive 37 of 94, four-block 14 of 16, lossless 14 of 28,
  noise (intervals over 1 KiB) 6 of 47;
- failed intervals 4 to 40 (median 9). All 75 lost swap edits change the
  size nibble.
The cause is resynchronization again, now against true repairs. Under true
table damage, some intervals that read the damaged code still end cleanly
with wrong content. The criterion trusts them and rejects the true
repair. The shorter the intervals, the more of them resync. "Clean" is
weak evidence of right in exactly the case the criterion relied on.

Validate chose the floor of 6 without the criterion: one rule, no second
decode, 320 true names. A hybrid would have named 336: the criterion at 4
or 5 failed intervals, the floor alone from 6, both zero false. A
possible refinement, not built: weigh an edit by how many clean intervals
read its entries against how many failing ones do. The false edit above
is read by nearly every interval and explains 5 failures. Validate will
consider it if it reaches zero false names at a lower floor with more
true names.

In all: 320 of 3,600 table-damage cases are named exactly at the scan's
end. Before this work, the stop alone named the byte in 10 of 600 random
single-byte cases.

## Fourth pass: weighting an edit by who reads it

The refinement left open above, now measured. For a named edit, count
the scan's intervals that end in an RST and read its entries under the
file's own tables (either entry of a swap): `clean` ones and `failing`
ones. Keep the name only when `clean <= w * failing`. An experiment build
logged both counts for every name with the floor lowered to 2, so one
sweep gives every floor and weight. With w = inf it reproduced the table
above exactly.

The same 21,600 + 3,600 sweep (false / true exact names):

| floor | w = 0.5 | w = 1 | w = 2 | w = 4 | w = 8 | w = inf |
|---|---|---|---|---|---|---|
| 4 | 0/264 | 1/318 | 1/352 | 1/372 | 1/379 | 10/379 |
| 5 | 0/258 | 0/309 | 0/340 | 0/354 | 0/356 | 4/356 |
| 6 | 0/243 | 0/283 | 0/309 | 0/319 | 0/320 | 0/320 |

At floor 5, the true names read at most 7.8 clean intervals per failing
one (median 0.07). The four false names read 58 against 5 (11.6). Floor
5 with w = 8 was then fixed as the candidate before a held-out run: the
same fixtures and profiles with new seeds (20261130 for the false side,
0x6a70656731 for the true side):

| floor | w = 0.5 | w = 1 | w = 2 | w = 4 | w = 8 | w = inf |
|---|---|---|---|---|---|---|
| 4 | 2/256 | 2/307 | 2/340 | 2/354 | 2/363 | 9/363 |
| 5 | 0/245 | 0/293 | 0/324 | 0/335 | 0/340 | 2/340 |
| 6 | 0/230 | 0/270 | 0/296 | 0/304 | 0/306 | **1**/306 |

**The shipped rule (floor 6, no weight) drew a false name on the held-out
seeds**: `baseline_128x128_dri4.jpg` with one byte changed in each of
eight intervals (round 123), tables intact. Six intervals fail, and
swapping AC 0's symbols 0x01 and 0x02 makes every interval decode
cleanly. It is the same chance fit as the four at floor 5 above: 57 clean
intervals read those entries against 6 failing (9.5 to 1).

The candidate held: floor 5 with w = 8 drew 0 false names and 340 true,
against floor 6's 1 false and 306 true. Over both runs: 0 false in
43,200 entropy-only cases, and 696 of 7,200 true names, against 626 at
floor 6. The margin is narrow: the largest true ratio is 7.8 in both
runs, the smallest false one 9.5. A weight between them separates every
case seen so far.

**Shipped (fix):** the weight w = 8 at the existing floor of 6
(`section_watch.scan_end_read_weight`). It removes the held-out false
name and loses no true name in either run (320 and 306). Lowering the
floor to 5 as well would name 36 and 34 more true cases at zero false;
that is validate's decision.

### Third run, pre-registered (validate's condition, 2026-11-29)

Validate approved floor 6 with w = 8 (ccd4deb) and made floor 5 with
w = 8 conditional on a third held-out run, frozen in advance. Recorded
here, and pushed, before the run:

- **Rule:** ccd4deb's scan-end logic (read weight
  `scan_end_read_weight = 8`) with `scan_end_floor = 5`. That one
  constant is the only change, local candidate commit fb50520.
- **Seeds, not used before:** false side 20261202, true side master
  0x6a70656733.
- **Fixed parameters:** the same six fixtures; the false side runs K = 2
  to 10 and BURST 1 and 2, 200 rounds each (21,600 cases); the true side
  runs the three profiles, 200 rounds each (3,600 cases).
- **Decision:** zero false names ships floor 5 with w = 8. Any false
  name keeps floor 6 with w = 8, and the case goes to validate. Either
  way, the report gives the closest false and true clean-to-failing
  ratios over all three runs.

### Third run, result: floor 5 with w = 8 ships

The frozen candidate (fb50520) on the registered seeds: **0 false names,
365 true exact names**. A logging build (floor 2, no weight, read counts
in the detail) on the same seeds reproduces that count and gives the
full table:

| floor | w = 0.5 | w = 1 | w = 2 | w = 4 | w = 8 | w = inf |
|---|---|---|---|---|---|---|
| 4 | 1/274 | 1/334 | 1/363 | 1/384 | 1/399 | 14/399 |
| 5 | 0/261 | 0/318 | 0/342 | 0/360 | 0/365 | 4/365 |
| 6 | 0/245 | 0/291 | 0/312 | 0/330 | 0/330 | **1**/330 |

Floor 6 with no weight drew another false name here, the same 57-to-6
chance fit. Over all three runs, at floor 5:

| run | true names | largest true ratio | false names without the weight | smallest false ratio |
|---|---|---|---|---|
| first | 356 | 7.80 | 4 | 11.60 (58/5) |
| held-out | 340 | 7.80 | 2 | 9.50 (57/6) |
| third | 365 | 7.80 | 4 | 9.50 (57/6) |

The largest true ratio is the same case shape in every run: the
progressive fixture's DC table, a first-symbol edit read by 39 clean
intervals against 5 failing. The weight of 8 sits between 7.8 and 9.5.
The margin is narrow, so a weight between those two values separates
every case seen, but one just outside the sampled shapes could cross it.

With both rules, 64,800 entropy-only cases drew no false name, and
1,061 of 10,800 table-damage cases were named exactly, against 956 at
floor 6 with or without the weight (without it, floor 6 drew 2 false
names).
Validate's condition is met, and floor 5 with w = 8 ships.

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
another table or byte, or several tables; `NAMING_SCANEND_LOG=1` prints
the failed-interval count of each exact scan-end name. The false side:

```sh
NAMING_SCANEND_LOG=1 luajit tools/coverage/entropy_false_attribution.lua \
  JPEGZ 200 20261129 BURST K FIXTURE...
```

with BURST 1 or 2 and K the number of damaged intervals.
`tools/coverage/scan_end_sweep.bash JPEGZ CORRUPTION_READER OUT_DIR` runs
both sides of the third pass over the six fixtures and prints the names by
floor; build JPEGZ with `scan_end_floor` lowered to 2 to see floors 2 to 5. One case replays alone with
`corruption-reader corrupt jpeg_huffman_byte --master 0x6a7065677a --round N -o case.jpg FIXTURE`.
