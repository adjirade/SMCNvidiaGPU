#!/bin/bash
# Build and install the nvidia-smi compatible command into /usr/local/bin.
#
#   sudo ./install.sh            build + install to /usr/local/bin/nvidia-smi
#   sudo ./install.sh --uninstall
#   ./install.sh --help
#
# The menu bar app already carries the same command, so this script is only for people
# who want it without installing the app. Needs the Command Line Tools (clang).
set -euo pipefail
cd "$(dirname "$0")"

TARGET=/usr/local/bin/nvidia-smi

case "${1:-}" in
    "")
        ;;
    --uninstall)
        [ "$(id -u)" -eq 0 ] || { echo "Run with sudo: sudo ./install.sh --uninstall" >&2; exit 1; }
        rm -f "$TARGET"
        echo "removed $TARGET"
        exit 0 ;;
    -h|--help)
        cat <<'USAGE'
Usage: sudo ./install.sh [--uninstall]

  (no option)   compile nvidia-smi.c and install it to /usr/local/bin/nvidia-smi
  --uninstall   remove /usr/local/bin/nvidia-smi
  -h, --help    show this help
USAGE
        exit 0 ;;
    *)
        echo "STOP: unknown argument $1" >&2
        exit 2 ;;
esac

if [ "$(id -u)" -ne 0 ]; then
    echo "Run with sudo: sudo ./install.sh" >&2
    exit 1
fi

[ -f nvidia-smi.c ] || { echo "STOP: nvidia-smi.c not found in $PWD" >&2; exit 1; }
if ! command -v clang >/dev/null 2>&1; then
    echo "clang not found. Install the Command Line Tools: xcode-select --install" >&2
    exit 1
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
clang -O2 -o "$TMP/nvidia-smi" nvidia-smi.c \
    -framework IOKit -framework CoreFoundation -framework CoreGraphics
install -m 755 "$TMP/nvidia-smi" "$TARGET"
echo "installed $TARGET  ($("$TARGET" -V))"
