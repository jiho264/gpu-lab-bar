#!/bin/zsh
# Build GpuLabBar.app, install it to ~/Applications and register a LaunchAgent
# so it starts at login and is restarted if it dies.
set -euo pipefail
cd "${0:A:h}"

NAME=GpuLabBar
LABEL=io.github.gpu-lab-bar
APP="$HOME/Applications/$NAME.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
HOSTS="$HOME/.config/gpu-lab-bar/hosts"

if [ ! -f "$HOSTS" ]; then
  mkdir -p "${HOSTS:h}"
  cp hosts.example "$HOSTS"
  chmod 600 "$HOSTS"
  echo "edit $HOSTS (your ssh aliases), then run ./install.sh again" >&2
  exit 1
fi

mkdir -p "$APP/Contents/MacOS"
swiftc -O -o "$APP/Contents/MacOS/$NAME" Sources/main.swift

cat > "$APP/Contents/Info.plist" <<PLIST_END
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleExecutable</key><string>$NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>Reads GPU status from your servers over ssh.</string>
</dict></plist>
PLIST_END
codesign --force --sign - "$APP" >/dev/null 2>&1 || true

mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PLIST_END
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/$NAME</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
</dict></plist>
PLIST_END

launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
# bootout is asynchronous: retry bootstrap until the old instance is gone
for i in 1 2 3 4 5; do
  sleep 1
  launchctl bootstrap "gui/$UID" "$PLIST" 2>/dev/null && break
  [ $i -eq 5 ] && { echo "bootstrap failed" >&2; exit 1; }
done
echo "installed: $APP (LaunchAgent $LABEL)"
