# Project corruption profiles

`./corruption-coverage` points `CORRUPTION_READER_PROFILES` here, so these
profiles sit beside corruption-reader's built-in ones (`--profiles NAME`).

| File | Source | Damage |
|---|---|---|
| `dht_counts.json` | corruption_reader, a stopgap written for jpegz on 2026-11-28 | count bytes of a random DHT segment |
| `jpeg_huffman_byte.json` | corruption_reader `examples/` at ac7a80b, unmodified | one byte of one Huffman table in the main image (its 16 counts or its symbols) changed to another value; never inside an EXIF thumbnail |
| `jpeg_huffman_table.wat` | corruption_reader `examples/` at ac7a80b, unmodified | the WAT locator `jpeg_huffman_byte` uses: walks segments by length from SOI, skips entropy-coded data, and emits one table's counts or symbols |

`jpeg_huffman_byte` needs corruption-reader 0.9 (WAT locators), the version
`tools/coverage/flake.lock` pins. Refresh these copies when that pin moves.
