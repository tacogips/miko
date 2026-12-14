#!/bin/sh
set -eu
mkdir -p .raven
work=$(mktemp -d .raven/reference.XXXXXXXX)
git -C "${NOKO_ROOT:-../noko}" show 3c7ee3803cbf1a57c79f0bdfd16bedb5c5fa20e7:crates/ai-agents/noko-ai-agents/src/core/vendor.rs >"$work/vendor.rs"
cp tests/reference.rs "$work/main.rs"
mise x rust@1.100.1 -- rustc --edition=2024 "$work/main.rs" -o "$work/vendors"
"$work/vendors" >"$work/vendors.tsv"
cmp tests/vendors.tsv "$work/vendors.tsv"
test "$(wc -l < "$work/vendors.tsv")" -eq 14
