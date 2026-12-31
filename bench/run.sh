#!/bin/bash
# Times decoding inside the Rive runtime. Interpreted, or with --aot and RIVE_WASM_AOT_SYNC=o3 compiled ahead of time.
here="$(cd "$(dirname "$0")" && pwd)"
RIVE=${RIVE:-rive}
project=$(mktemp -d)
trap 'rm -rf "$project"' EXIT

rsync -a --exclude '*.md' --exclude '*.rml' --exclude '*.yaml' --exclude '*example*' --exclude '*.drc' "$here/../lib/" "$project/lib/"
cp "$here/main.as" "$here"/../assets/{avocado,waterbottle,sphere_10k,seq_spherecolor,corset,bunny}.drc "$project/"
printf 'name: draco_bench\nmain: main\nscripting: wasm\n' > "$project/rive.yaml"

"$RIVE" "$project" "$@" --advance=120 --screenshot="$project/bench.png" 2>&1 | grep -E "bench [a-z]|tier|error"
