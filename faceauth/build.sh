#!/bin/bash
# Build the Rust PAM module for sudo face approval.
#     faceauth/build.sh  → faceauth/build/pam_faceauth.so
# Install (needs admin; done separately):
#     /usr/local/lib/pam/pam_faceauth.so + /etc/pam.d/sudo_local
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$HERE/build"
export PATH="$HOME/.cargo/bin:$PATH"
(cd "$HERE" && cargo build --release)
cp "$HERE/target/release/libpam_faceauth.dylib" "$HERE/build/pam_faceauth.so"
echo "built: $HERE/build/pam_faceauth.so"
