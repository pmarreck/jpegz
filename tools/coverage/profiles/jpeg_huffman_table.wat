;; A WAT profile: noise in one Huffman table (DHT) of a JPEG's main image.
;; locate walks the segments from SOI, steps over every other segment by its
;; length (so an EXIF thumbnail inside APP1 is never parsed) and over each
;; scan's entropy-coded data, collects every table of every DHT segment, picks
;; one, and emits its 16 count bytes or its symbols. mutate, by `mode`:
;; 0 changes `bytes` distinct bytes of that region, each to one of the other
;; 255 values; 1 swaps two bytes of it that hold different values (with
;; part=2, two symbols trade codes); 2 changes its first byte (with part=2,
;; the symbol of the table's shortest code, the one its scans use most).
(module
  (import "cr" "read" (func $read (param i64 i32 i32) (result i32)))
  (import "cr" "random_below" (func $below (param i64) (result i64)))
  (import "cr" "emit" (func $emit (param i64 i64)))
  (import "cr" "replace" (func $replace (param i64 i32 i32)))
  (import "cr" "param" (func $param (param i32 i32) (result i64)))
  (memory (export "memory") 1)
  (@custom "corruption_reader"
    "name=jpeg_huffman_table\n"
    "description=Noise in one Huffman table of a JPEG's main image (never its EXIF thumbnail): its counts or its symbols\n"
    "param.bytes=1\n"
    "param.part=0\n"
    "param.mode=0\n")
  ;; Memory: 0 one-byte reads, 8 a replacement byte, 16, 32 and 48 parameter
  ;; names, 64 a table head (class/id and 16 counts), 1024 the table list
  ;; (start and symbol count, 8 bytes each, up to 256 tables), 8192 a scan buffer.
  (data (i32.const 16) "bytes")
  (data (i32.const 32) "part")
  (data (i32.const 48) "mode")
  (global $max_tables i32 (i32.const 256))

  ;; the byte at $at, or -1 at or past the end
  (func $byte (param $at i64) (result i32)
    (if (result i32) (i32.eq (call $read (local.get $at) (i32.const 0) (i32.const 1)) (i32.const 1))
      (then (i32.load8_u (i32.const 0)))
      (else (i32.const -1))))

  (func $u16be (param $at i64) (result i32)
    (i32.or
      (i32.shl (call $byte (local.get $at)) (i32.const 8))
      (call $byte (i64.add (local.get $at) (i64.const 1)))))

  ;; Appends the tables of the DHT payload [$start, $end) to the list after
  ;; its first $n entries; returns the new count. A table that does not fit
  ;; ends the payload.
  (func $add_tables (param $start i64) (param $end i64) (param $n i32) (result i32)
    (local $t i64) (local $sum i64) (local $i i32)
    (local.set $t (local.get $start))
    (block $done (loop $next
      (br_if $done (i64.gt_u (i64.add (local.get $t) (i64.const 17)) (local.get $end)))
      (br_if $done (i32.ge_u (local.get $n) (global.get $max_tables)))
      (br_if $done (i32.ne (call $read (local.get $t) (i32.const 64) (i32.const 17)) (i32.const 17)))
      (local.set $sum (i64.const 0))
      (local.set $i (i32.const 1))
      (block $summed (loop $count
        (br_if $summed (i32.gt_u (local.get $i) (i32.const 16)))
        (local.set $sum (i64.add (local.get $sum)
          (i64.extend_i32_u (i32.load8_u (i32.add (i32.const 64) (local.get $i))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $count)))
      (br_if $done (i64.gt_u (i64.add (i64.add (local.get $t) (i64.const 17)) (local.get $sum)) (local.get $end)))
      (i64.store (i32.add (i32.const 1024) (i32.shl (local.get $n) (i32.const 4))) (local.get $t))
      (i64.store (i32.add (i32.const 1032) (i32.shl (local.get $n) (i32.const 4))) (local.get $sum))
      (local.set $n (i32.add (local.get $n) (i32.const 1)))
      (local.set $t (i64.add (i64.add (local.get $t) (i64.const 17)) (local.get $sum)))
      (br $next)))
    (local.get $n))

  ;; The position of the FF that starts the next marker at or after $p,
  ;; skipping stuffed FF 00 and restart markers in entropy-coded data, or
  ;; $len when there is none.
  (func $next_marker (param $p i64) (param $len i64) (result i64)
    (local $got i32) (local $i i32) (local $b i32)
    (block $none (loop $chunk
      (br_if $none (i64.ge_u (local.get $p) (local.get $len)))
      (local.set $got (call $read (local.get $p) (i32.const 8192) (i32.const 4096)))
      (br_if $none (i32.eqz (local.get $got)))
      (local.set $i (i32.const 0))
      (block $scanned (loop $scan
        (br_if $scanned (i32.ge_u (local.get $i) (local.get $got)))
        (if (i32.eq (i32.load8_u (i32.add (i32.const 8192) (local.get $i))) (i32.const 0xFF))
          (then
            (local.set $b (call $byte (i64.add (i64.add (local.get $p) (i64.extend_i32_u (local.get $i))) (i64.const 1))))
            (if (i32.and
                  (i32.and (i32.ne (local.get $b) (i32.const 0x00)) (i32.ne (local.get $b) (i32.const 0xFF)))
                  (i32.or (i32.lt_u (local.get $b) (i32.const 0xD0)) (i32.gt_u (local.get $b) (i32.const 0xD7))))
              (then (return (i64.add (local.get $p) (i64.extend_i32_u (local.get $i))))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $scan)))
      (local.set $p (i64.add (local.get $p) (i64.extend_i32_u (local.get $got))))
      (br $chunk)))
    (local.get $len))

  ;; part: 1 counts, 2 symbols, 0 either (symbols only for a table that has
  ;; some). Emits nothing for a file that is not a JPEG or has no tables.
  (func (export "locate") (param $len i64) (result i32)
    (local $pos i64) (local $m i32) (local $seg i64) (local $end i64)
    (local $n i32) (local $k i32) (local $t i64) (local $sum i64) (local $part i64)
    (local.set $part (call $param (i32.const 32) (i32.const 4)))
    (if (i64.gt_u (local.get $part) (i64.const 2)) (then (return (i32.const 1))))
    (if (i64.lt_u (local.get $len) (i64.const 4)) (then (return (i32.const 0))))
    (if (i32.ne (call $u16be (i64.const 0)) (i32.const 0xFFD8)) (then (return (i32.const 0))))
    (local.set $pos (i64.const 2))
    (block $walked (loop $segment
      (br_if $walked (i64.gt_u (i64.add (local.get $pos) (i64.const 2)) (local.get $len)))
      (br_if $walked (i32.ne (call $byte (local.get $pos)) (i32.const 0xFF)))
      (local.set $m (call $byte (i64.add (local.get $pos) (i64.const 1))))
      ;; a fill byte before a marker
      (if (i32.eq (local.get $m) (i32.const 0xFF))
        (then (local.set $pos (i64.add (local.get $pos) (i64.const 1))) (br $segment)))
      (br_if $walked (i32.eq (local.get $m) (i32.const 0xD9)))
      ;; markers without a length: TEM and RST0..RST7
      (if (i32.or (i32.eq (local.get $m) (i32.const 0x01))
            (i32.and (i32.ge_u (local.get $m) (i32.const 0xD0)) (i32.le_u (local.get $m) (i32.const 0xD7))))
        (then (local.set $pos (i64.add (local.get $pos) (i64.const 2))) (br $segment)))
      (br_if $walked (i64.gt_u (i64.add (local.get $pos) (i64.const 4)) (local.get $len)))
      (local.set $seg (i64.extend_i32_u (call $u16be (i64.add (local.get $pos) (i64.const 2)))))
      (br_if $walked (i64.lt_u (local.get $seg) (i64.const 2)))
      (local.set $end (i64.add (i64.add (local.get $pos) (i64.const 2)) (local.get $seg)))
      (br_if $walked (i64.gt_u (local.get $end) (local.get $len)))
      (if (i32.eq (local.get $m) (i32.const 0xC4))
        (then (local.set $n (call $add_tables (i64.add (local.get $pos) (i64.const 4)) (local.get $end) (local.get $n)))))
      ;; after a scan header, its entropy-coded data runs to the next marker
      (local.set $pos (if (result i64) (i32.eq (local.get $m) (i32.const 0xDA))
        (then (call $next_marker (local.get $end) (local.get $len)))
        (else (local.get $end))))
      (br $segment)))
    (if (i32.eqz (local.get $n)) (then (return (i32.const 0))))
    (local.set $k (i32.wrap_i64 (call $below (i64.extend_i32_u (local.get $n)))))
    (local.set $t (i64.load (i32.add (i32.const 1024) (i32.shl (local.get $k) (i32.const 4)))))
    (local.set $sum (i64.load (i32.add (i32.const 1032) (i32.shl (local.get $k) (i32.const 4)))))
    (if (i64.eqz (local.get $part))
      (then (local.set $part
        (if (result i64) (i64.eqz (local.get $sum))
          (then (i64.const 1))
          (else (i64.add (i64.const 1) (call $below (i64.const 2))))))))
    (if (i64.eq (local.get $part) (i64.const 1))
      (then (call $emit (i64.add (local.get $t) (i64.const 1)) (i64.const 16)))
      (else
        (if (i64.eqz (local.get $sum)) (then (return (i32.const 0))))
        (call $emit (i64.add (local.get $t) (i64.const 17)) (local.get $sum))))
    (i32.const 0))

  (func (export "mutate") (param $len i64) (result i32)
    (local $mode i64)
    (local.set $mode (call $param (i32.const 48) (i32.const 4)))
    (if (i64.eq (local.get $mode) (i64.const 1)) (then (return (call $swap (local.get $len)))))
    (if (i64.eq (local.get $mode) (i64.const 2)) (then (return (call $first (local.get $len)))))
    (if (i64.ne (local.get $mode) (i64.const 0)) (then (return (i32.const 2))))
    (call $sample (local.get $len)))

  ;; the byte at $at as one of the other 255 values, in the replacement slot
  (func $other (param $at i64)
    (i32.store8 (i32.const 8)
      (i32.xor (call $byte (local.get $at)) (i32.wrap_i64 (i64.add (i64.const 1) (call $below (i64.const 255)))))))

  ;; mode 2: the first byte becomes another value
  (func $first (param $len i64) (result i32)
    (if (i64.eqz (local.get $len)) (then (return (i32.const 0))))
    (call $other (i64.const 0))
    (call $replace (i64.const 0) (i32.const 8) (i32.const 1))
    (i32.const 0))

  ;; mode 1: a random byte, and a random one of the bytes holding another
  ;; value, trade places; a region of one repeated value has nothing to swap
  (func $swap (param $len i64) (result i32)
    (local $i i64) (local $j i64) (local $p i64) (local $n i64) (local $k i64)
    (local $vi i32) (local $lo i64) (local $hi i64) (local $vlo i32) (local $vhi i32)
    (if (i64.lt_u (local.get $len) (i64.const 2)) (then (return (i32.const 0))))
    (local.set $i (call $below (local.get $len)))
    (local.set $vi (call $byte (local.get $i)))
    (block $counted (loop $count
      (br_if $counted (i64.ge_u (local.get $p) (local.get $len)))
      (if (i32.ne (call $byte (local.get $p)) (local.get $vi))
        (then (local.set $n (i64.add (local.get $n) (i64.const 1)))))
      (local.set $p (i64.add (local.get $p) (i64.const 1)))
      (br $count)))
    (if (i64.eqz (local.get $n)) (then (return (i32.const 0))))
    (local.set $k (call $below (local.get $n)))
    (local.set $p (i64.const 0))
    (block $found (loop $find
      (if (i32.ne (call $byte (local.get $p)) (local.get $vi))
        (then
          (if (i64.eqz (local.get $k)) (then (local.set $j (local.get $p)) (br $found)))
          (local.set $k (i64.sub (local.get $k) (i64.const 1)))))
      (local.set $p (i64.add (local.get $p) (i64.const 1)))
      (br $find)))
    (if (i64.lt_u (local.get $i) (local.get $j))
      (then (local.set $lo (local.get $i)) (local.set $hi (local.get $j)))
      (else (local.set $lo (local.get $j)) (local.set $hi (local.get $i))))
    (local.set $vlo (call $byte (local.get $lo)))
    (local.set $vhi (call $byte (local.get $hi)))
    (i32.store8 (i32.const 8) (local.get $vhi))
    (call $replace (local.get $lo) (i32.const 8) (i32.const 1))
    (i32.store8 (i32.const 8) (local.get $vlo))
    (call $replace (local.get $hi) (i32.const 8) (i32.const 1))
    (i32.const 0))

  ;; mode 0, selection sampling: position i is chosen with probability
  ;; need/(len - i), so exactly `bytes` distinct positions come out, in order.
  (func $sample (param $len i64) (result i32)
    (local $need i64) (local $i i64)
    (local.set $need (call $param (i32.const 16) (i32.const 5)))
    (if (i64.lt_s (local.get $need) (i64.const 1)) (then (return (i32.const 1))))
    (if (i64.gt_u (local.get $need) (local.get $len)) (then (local.set $need (local.get $len))))
    (block $done (loop $next
      (br_if $done (i64.eqz (local.get $need)))
      (if (i64.lt_u (call $below (i64.sub (local.get $len) (local.get $i))) (local.get $need))
        (then
          (call $other (local.get $i))
          (call $replace (local.get $i) (i32.const 8) (i32.const 1))
          (local.set $need (i64.sub (local.get $need) (i64.const 1)))))
      (local.set $i (i64.add (local.get $i) (i64.const 1)))
      (br $next)))
    (i32.const 0))
)
