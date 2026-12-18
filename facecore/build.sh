#!/bin/bash
# Build facecore: libfacecore.a (untuk di-link ke app Swift) dan facecore-cli (untuk uji).
#
#     facecore/build.sh
#
# ORT_DYLIB_PATH menunjuk dylib ONNX Runtime yang di-vendor; ort memerlukannya saat build dan saat run.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
export ORT_DYLIB_PATH="$HERE/vendor/onnxruntime/libonnxruntime.1.22.0.dylib"
export PATH="$HOME/.cargo/bin:$PATH"
if [ ! -f "$ORT_DYLIB_PATH" ]; then
    echo "missing $ORT_DYLIB_PATH" >&2
    exit 1
fi
cd "$HERE"
cargo build --release
echo "built: $HERE/target/release/libfacecore.a"
echo "       $HERE/target/release/facecore-cli"
