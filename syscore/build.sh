#!/bin/bash
# Build syscore: libsyscore.a (linked into the Swift app).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
export PATH="$HOME/.cargo/bin:$PATH"
cd "$HERE"
cargo build --release
echo "built: $HERE/target/release/libsyscore.a"
