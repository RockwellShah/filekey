#!/bin/sh
# Collects the licenses of everything that's in FileKey into one text, for its packages:
#   licenses/make.sh FILE
# It needs cargo-about (`cargo install cargo-about --features cli --locked`).
set -eu
out="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
cd "$(dirname "$0")/.."
cargo fetch --locked
cargo about generate --locked --offline --config licenses/about.toml --manifest-path app/Cargo.toml --output-file "$out" licenses/licenses.hbs
