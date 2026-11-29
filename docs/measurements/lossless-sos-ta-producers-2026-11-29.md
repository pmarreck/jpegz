# Producer check: SOS Ta in lossless scans, 2026-11-29

Validate ruled on 2026-11-29 that a nonzero SOS Ta in a lossless (SOF3)
scan is finding 75: WARN for 1 to 3 and FAIL above 3. T.81 Table B.3 gives
Ta = 0 for lossless, and no lossless decode reads it. Validate asked for a
count over real lossless producers before the change shipped. If some
producer wrote 1 to 3 routinely, WARN would stand. If one wrote a value
above 3, that would be a known-defect candidate for the owner.

## Method

`tools/survey/lossless_sos_ta.lua` finds every lossless stream embedded in
a file (DNG and CR2 tiles, DICOM fragments, plain JPEG) by structure, not
by a stray FF C3 byte:
- an SOF3 whose length is 8 + 3·Nf, with 2 ≤ P ≤ 16 and 1 ≤ Nf ≤ 4;
- then the next SOS whose length is 6 + 2·Ns, with Ns ≤ Nf and every
  component one the SOF3 declares.

It counts the Ta of each scan component.

## Results

| Source | Files | Lossless streams | Ta values |
|---|---:|---:|---|
| Local raw corpus: DNG | 18 | 966 | 0 |
| Local raw corpus: Sony ARW | 19 | 54 | 0 |
| Local raw corpus: Canon CR2 | 17 | 16 | 0 |
| Local raw corpus: TIFF (JPEG-compressed) | 167 | 1 | 0 |
| Local raw corpus, all files (the rows above and 289 others: DCR, logs, tool outputs) | 510 | 1,037 | 0 (2,269 components) |
| DNG ground-truth examples | 7 | 3 | 0 (6) |
| CR2 ground-truth example and CR2 fixture | 2 | 2 | 0 (6) |
| ffmpeg 8.1.2 `-c:v ljpeg`, bgr24 and yuv420p | 2 | 2 | 0 (6) |
| libjpeg-turbo 3.2.1 `cjpeg -lossless` (this repo's lossless fixtures) | all | all | 0 |
| Local DICOM examples | 3 | 0 | none (no lossless JPEG in them) |

Every Ta in 1,044 lossless streams is 0. They come from camera raw writers
(DNG, Sony, Canon), ffmpeg and libjpeg-turbo. Nothing
contradicts WARN for 1 to 3 or FAIL above 3. DICOM lossless (transfer
syntax 1.2.840.10008.1.2.4.70) was not covered, since no local sample
holds one.

## Reproduce

```sh
luajit tools/survey/lossless_sos_ta.lua FILE...
```

It prints one line per file that holds a lossless stream, then the totals.
