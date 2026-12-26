#!/usr/bin/env bash
# lz4.mojo against the `lz4` command-line tool (the reference implementation,
# from conda-forge's lz4-c in the pixi environment), both ways:
#
#   1. our frames (sizes 0 B to 9 MB, levels -3 to 12) decode with the tool
#      to the bytes they were made from;
#   2. the tool's frames of the same inputs decode with ours: its fast, HC and
#      optimal levels, every block size, linked and independent blocks, with
#      and without block checksums, content checksum and content size;
#   3. our raw blocks round-trip into an output of the exact size;
#   4. truncated frames raise, a flipped bit never yields different bytes, and
#      damaged raw blocks never write outside the output.
set -euo pipefail
cd "$(dirname "$0")/.."

w=build/cli-test
rm -rf "$w"
mkdir -p "$w/cli"
# shellcheck disable=SC2086
mojo build ${CLI_CHECK_FLAGS:-} test/cli_check.mojo -I src -o build/cli-check

./build/cli-check gen "$w"

n=0
while read -r z raw; do
    if ! lz4 -q -d -c "$z" | cmp -s - "$raw"; then
        echo "FAIL: lz4 -d $z differs from $raw" >&2
        exit 1
    fi
    n=$((n + 1))
done < "$w/ours.txt"
echo "cli-test: $n of our frames decoded by the lz4 tool"

list="$w/cli.txt"
: > "$list"
i=0
for raw in "$w"/raw/*.raw; do
    name=$(basename "$raw" .raw)
    for flags in "-1" "-9" "-12" "--fast=5" "-B4 -BD" "-B4 -BI" "-B5 -BD -9" \
        "-B6 -BX" "-B7 -BD -BX --content-size" "-B4 -BD --no-frame-crc" \
        "--content-size --no-frame-crc -12 -BD"; do
        i=$((i + 1))
        # shellcheck disable=SC2086
        lz4 -q -c $flags "$raw" > "$w/cli/$i.lz4"
        echo "$w/cli/$i.lz4 $raw" >> "$list"
    done
done
./build/cli-check check "$list"

./build/cli-check blocks "$w"/raw/*.raw
echo "cli-test: raw blocks round-trip at every level"

for f in words-300 zeros-300 words-4096; do
    lz4 -q -c -B4 -BD -BX --content-size "$w/raw/$f.raw" > "$w/cli/$f.c.lz4"
    lz4 -q -c -B4 -BD "$w/raw/$f.raw" > "$w/cli/$f.d.lz4"
    ./build/cli-check corrupt "$w/cli/$f.c.lz4" "$w/cli/$f.d.lz4"
done
echo "cli-test: no damaged frame decodes to different bytes"
./build/cli-check fuzz "$w/raw/words-65536.raw" "$w/raw/periods-65536.raw"
