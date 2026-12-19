#!/bin/bash
# Install the menu bar app and start it at login.
#
#   app/install.sh                 user-level install (no sudo): ~/Applications + ~/Library/LaunchAgents
#   sudo app/install.sh --system   system-wide install: /Applications + /Library/LaunchAgents
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC="$HERE/build/SMCNvidiaGPUStatus.app"
DEST=""
LABEL=com.nullmoth.smcngpustatus
MODE=user

case "${1:-}" in
    "") ;;
    --system) MODE=system ;;
    -h|--help)
        cat <<'USAGE'
Usage: app/install.sh [--system]

  (no option)  install for the current user: ~/Applications/SMCNvidiaGPUStatus.app
               and ~/Library/LaunchAgents/com.nullmoth.smcngpustatus.plist
  --system     install for all users: /Applications/SMCNvidiaGPUStatus.app
               and /Library/LaunchAgents/com.nullmoth.smcngpustatus.plist (needs sudo)

Build first with app/build.sh. Release layout: put SMCNvidiaGPUStatus.app next to this script.
USAGE
        exit 0 ;;
    *) echo "STOP: unknown argument $1"; exit 2 ;;
esac

if [ "$MODE" = system ]; then
    [ "$(id -u)" = 0 ] || { echo "STOP: --system needs sudo"; exit 2; }
    DEST=/Applications/SMCNvidiaGPUStatus.app
    PLIST=/Library/LaunchAgents/$LABEL.plist
    CONSOLE_USER=$(stat -f%Su /dev/console)
    CONSOLE_UID=$(id -u "$CONSOLE_USER")
else
    DEST="$HOME/Applications/SMCNvidiaGPUStatus.app"
    PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
    CONSOLE_UID=$(id -u)
    mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
fi

# Release layout: the app bundle next to this script.
if [ ! -d "$SRC" ] && [ -d "$HERE/SMCNvidiaGPUStatus.app" ]; then
    SRC="$HERE/SMCNvidiaGPUStatus.app"
fi
[ -d "$SRC" ] || { echo "STOP: build first with app/build.sh (or unpack SMCNvidiaGPUStatus.app next to this script)"; exit 1; }

launchctl bootout "gui/$CONSOLE_UID/$LABEL" 2>/dev/null || true
rm -rf "$DEST"
ditto "$SRC" "$DEST"
mkdir -p "$(dirname "$PLIST")"

cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$LABEL</string>
	<key>ProgramArguments</key>
	<array><string>/usr/bin/open</string><string>-a</string><string>$DEST</string></array>
	<key>RunAtLoad</key><true/>
	<key>LimitLoadToSessionType</key><string>Aqua</string>
	<key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PL
chmod 644 "$PLIST"
plutil -lint "$PLIST" >/dev/null

if [ "$MODE" = system ]; then
    chown -R root:wheel "$DEST"; chown root:wheel "$PLIST"
    launchctl bootstrap "gui/$CONSOLE_UID" "$PLIST" 2>/dev/null || true
    launchctl asuser "$CONSOLE_UID" /usr/bin/open -a "$DEST" 2>/dev/null || open -a "$DEST"
else
    launchctl bootstrap "gui/$CONSOLE_UID" "$PLIST" 2>/dev/null || true
    open -a "$DEST"
fi

echo "installed: $DEST"
echo "start at login: $PLIST"
