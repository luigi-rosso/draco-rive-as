#!/bin/bash
# Compares our decoder and encoder with Google's. DRACO_BUILD has to be built with
# -DCMAKE_CXX_FLAGS=-ffp-contract=off, since fused multiply-adds round normals differently from wasm.
set -e
cd "$(dirname "$0")"
DRACO_SRC=${DRACO_SRC:-$HOME/Projects/draco}
DRACO_BUILD=${DRACO_BUILD:-$DRACO_SRC/build}
RASC=${RASC:-$HOME/Projects/rive/packages/rasc/animascript/out/release/rasc}
AS_STD=${AS_STD:-$HOME/Projects/rive/packages/rasc/animascript/std}

clang++ -O2 -ffp-contract=off -std=c++17 -I "$DRACO_SRC/src" -I "$DRACO_BUILD" cppref/dump.cc "$DRACO_BUILD/libdraco.a" \
    -o cppref/dump
"$RASC" driver.as --root .. --path "$AS_STD" --lib "$AS_STD/assembly" --runtime stub -O -o driver.wasm

jobs=()
node exact.mjs driver.wasm & jobs+=($!)
node encode.mjs driver.wasm & jobs+=($!)
for part in 0 1 2 3; do
    node fuzz.mjs driver.wasm $part 4 & jobs+=($!)
done
for job in "${jobs[@]}"; do
    wait "$job"
done
echo "all right"
