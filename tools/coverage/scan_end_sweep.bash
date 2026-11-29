#!/usr/bin/env bash
# scan_end_sweep.bash JPEGZ CORRUPTION_READER OUT_DIR [ROUNDS]
#
# Both sides of the scan-end table-finding control
# (docs/measurements/huffman-table-damage-2026-11-29.md), over the six
# restart fixtures:
#   - false side: entropy-only damage, BURST 1 and 2 bytes in each of
#     K = 2..10 intervals (entropy_false_attribution.lua);
#   - true side: the three single-table damage profiles (huffman_naming.lua).
# Each table name logs the scan's failed-interval count to OUT_DIR/*.err
# ("SCAN_END N ..." on the false side, "SCAN_END_EXACT N ..." on the true
# side), so a floor F counts the lines with N >= F. Build JPEGZ with
# section_watch.zig's scan_end_floor lowered to 2 to see every floor.
# Deterministic for fixed inputs. CORRUPTION_READER is
# $(nix build ./tools/coverage --print-out-paths)/bin/corruption-reader.

set -u
cd "$(dirname "$0")/../.."
[ $# -ge 3 ] || { echo "usage: $0 JPEGZ CORRUPTION_READER OUT_DIR [ROUNDS]" >&2; exit 2; }
bin=$1 cr=$2 out=$3 rounds=${4:-200}
fx=tests/unit/fixtures
fixtures=(
	$fx/baseline_128x128_dri4.jpg
	$fx/huffman_restart_64x64_rgb420_progressive_1b.jpg
	$fx/huffman_restart_64x64_rgb_lossless_p1_rst1.jpg
	$fx/huffman_restart_40x144_rgb444_q100_noise.jpg
	$fx/huffman_restart_64x64_gray_1b.jpg
	$fx/huffman_restart_64x64_rgb420_1b.jpg
)
mkdir -p "$out"
for k in 2 3 4 5 6 7 8 9 10; do
	for burst in 1 2; do
		NAMING_SCANEND_LOG=1 NAMING_CASE="$out/false_case.jpg" \
			luajit tools/coverage/entropy_false_attribution.lua "$bin" "$rounds" 20261129 "$burst" "$k" "${fixtures[@]}" \
			2>"$out/false-b$burst-k$k.err" | grep '(all)' | sed "s/^/burst $burst, K $k: /"
	done
done
for profile in jpeg_huffman_byte jpeg_huffman_swap jpeg_huffman_first_symbol; do
	echo "== true side, $profile"
	NAMING_SCANEND_LOG=1 CORRUPTION_READER_PROFILES="$PWD/tools/coverage/profiles" NAMING_CASE="$out/true_case.jpg" \
		luajit tools/coverage/huffman_naming.lua "$cr" "$bin" 0x6a7065677a "$rounds" "$profile" "${fixtures[@]}" \
		2>"$out/true-$profile.err"
done
echo "== names by floor (false of $((rounds * 6 * 18)), true exact of $((rounds * 6 * 3)))"
for floor in 2 3 4 5 6; do
	f=$(cat "$out"/false-*.err | awk -v f="$floor" '$1 == "SCAN_END" && $2 >= f' | wc -l)
	t=$(cat "$out"/true-*.err | awk -v f="$floor" '$1 == "SCAN_END_EXACT" && $2 >= f' | wc -l)
	echo "floor $floor: false $f, true $t"
done
