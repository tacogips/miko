#!/bin/sh
set -eu

root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
trap 'exit 1' HUP INT TERM
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"

odin build vendor/raven/cli -out:"$scratch/raven"
"$scratch/raven" builds "$1"
"$scratch/raven" install .raven
