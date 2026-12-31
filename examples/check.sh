#!/bin/bash
# Runs every example through examples/tests.as with rive --test, in a project copy that holds lib/ beside examples/,
# since rive-cli resolves imports only inside the project. RIVE picks the CLI, and arguments go to it.
here="$(cd "$(dirname "$0")" && pwd)"
RIVE=${RIVE:-rive}
project=$(mktemp -d)
trap 'rm -rf "$project"' EXIT

mkdir -p "$project/examples"
rsync -a "$here/../lib/" "$project/lib/"
rm "$project/lib/"{rive.yaml,scene.rml}
cp "$here"/*.as "$project/examples/"
printf 'name: draco_examples\nscripting: wasm\n' > "$project/rive.yaml"

"$RIVE" "$project" --test "$@"
