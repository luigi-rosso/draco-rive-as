#!/bin/bash
# Compares our decoder and encoder with Google's. DRACO_BUILD has to be built with
# -DCMAKE_CXX_FLAGS=-ffp-contract=off, since fused multiply-adds round normals differently from wasm.
set -e
cd "$(dirname "$0")"
DRACO_SRC=${DRACO_SRC:-$HOME/Projects/draco}
DRACO_BUILD=${DRACO_BUILD:-$DRACO_SRC/build}
RASC=${RASC:-$HOME/Projects/rive/packages/rasc/animascript/out/release/rasc}
AS_STD=${AS_STD:-$HOME/Projects/rive/packages/rasc/animascript/std}
export RIVE_WEB=${RIVE_WEB:-$AS_STD/../../../runtime/src/wasm/web}

clang++ -O2 -ffp-contract=off -std=c++17 -I "$DRACO_SRC/src" -I "$DRACO_BUILD" cppref/dump.cc "$DRACO_BUILD/libdraco.a" \
    -o cppref/dump
# Builds the driver in $1/verify.
build() {
    "$RASC" "$1/verify/driver.as" --root "$1" --path "$AS_STD" --lib "$AS_STD/assembly" --runtime stub -O \
        -o "$1/verify/driver.wasm"
}
build ..

# The same without a least size for several cores, as most files here are small.
shared=$(mktemp -d)
trap 'rm -rf "$shared"' EXIT
mkdir "$shared/verify"
cp -R ../lib "$shared/lib"
cp driver.as "$shared/verify/"
sed 's/^const FEW_BYTES: i32 = .*/const FEW_BYTES: i32 = 0;/' ../lib/draco.as > "$shared/lib/draco.as"
if cmp -s ../lib/draco.as "$shared/lib/draco.as"; then
    echo "FEW_BYTES is not in lib/draco.as"
    exit 1
fi
build "$shared"

jobs=()
node exact.mjs driver.wasm & jobs+=($!)
node encode.mjs driver.wasm & jobs+=($!)
CORES=4 node exact.mjs "$shared/verify/driver.wasm" & jobs+=($!)
for part in 0 1 2 3; do
    node fuzz.mjs driver.wasm $part 4 & jobs+=($!)
    CORES=3 node fuzz.mjs "$shared/verify/driver.wasm" $part 4 & jobs+=($!)
done
for job in "${jobs[@]}"; do
    wait "$job"
done
echo "all right"
