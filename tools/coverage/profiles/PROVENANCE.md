# Project corruption profiles

`./corruption-coverage` points `CORRUPTION_READER_PROFILES` here, so these
profiles sit beside corruption-reader's built-in ones (`--profiles NAME`).

| File | Source | Damage |
|---|---|---|
| `dht_counts.json` | corruption_reader, a stopgap written for jpegz on 2026-11-28 | count bytes of a random DHT segment |
| `jpeg_huffman_byte.json` | corruption_reader `examples/` at ac7a80b (unchanged at 9fd3fd0), unmodified | one byte of one Huffman table in the main image (its 16 counts or its symbols) changed to another value; never inside an EXIF thumbnail |
| `jpeg_huffman_swap.json` | corruption_reader `examples/` at 9fd3fd0, unmodified | two symbols of one main-image table that hold different values exchanged (two symbols trade codes) |
| `jpeg_huffman_first_symbol.json` | corruption_reader `examples/` at 9fd3fd0, unmodified | the first symbol of one main-image table (its shortest code, the one its scans use most) changed to another value |
| `jpeg_huffman_table.wat` | corruption_reader `examples/` at 9fd3fd0, unmodified | the WAT module all three use: walks segments by length from SOI, skips entropy-coded data, and picks one table's counts or symbols; as a whole profile its `mutate` changes bytes (mode 0), swaps two (mode 1) or changes the first (mode 2) |

These need corruption-reader 0.9 at 9fd3fd0 or later (WAT locators and whole-module profiles), the version
`tools/coverage/flake.lock` pins. Refresh these copies when that pin moves.
