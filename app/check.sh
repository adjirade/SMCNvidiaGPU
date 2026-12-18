#!/bin/bash
# Small pre-build checks: Rust parser tests + headless app flags.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SYSCORE="$HERE/../syscore"

echo "== syscore cargo test"
export PATH="$HOME/.cargo/bin:$PATH"
(cd "$SYSCORE" && cargo test --release --quiet)

echo "== build app"
bash "$HERE/build.sh" >/dev/null
BIN="$HERE/build/SMCNvidiaGPUStatus.app/Contents/MacOS/SMCNvidiaGPUStatus"

echo "== alert rules"
"$BIN" --alert-test >/dev/null

echo "== cpu telemetry parse"
OUT=$("$BIN" --cpu-parse "temp 63 C | P 4300 MHz | E 2900 MHz | profile 1 | pl 70/95 W | ac 1 | thermal on" 2>/dev/null)
echo "$OUT" | grep -q "temperature: 63 C"
echo "$OUT" | grep -q "profile: boost (PL 70/95 W)"
echo "$OUT" | grep -q "P peak: 4300 MHz"

echo "== CPU / system readings are present"
"$BIN" --cpu-dump 2>/dev/null | grep -q "^cpu:"
SYS=$("$BIN" --sys-dump 2>/dev/null)
echo "$SYS" | grep -q "^memory:"
echo "$SYS" | grep -q "^disk:"
echo "$SYS" | grep -q "^battery:"

echo "all checks passed"
