#!/bin/zsh
# Собирает Печку, кладёт в ~/Applications и запускает при входе в систему.
set -euo pipefail
cd "${0:A:h}"
./build.sh

APP="$HOME/Applications/Печка.app"
PLIST="$HOME/Library/LaunchAgents/local.pechka.plist"
DOMAIN="gui/$(id -u)"

launchctl bootout "$DOMAIN/local.pechka" 2>/dev/null || true
pkill -f 'Печка.app/Contents/MacOS/Pechka' 2>/dev/null || true

mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$APP"
ditto "Печка.app" "$APP"

cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.pechka</string>
  <key>ProgramArguments</key>
  <array><string>$APP/Contents/MacOS/Pechka</string></array>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST

launchctl bootstrap "$DOMAIN" "$PLIST"
echo "Печка установлена в $APP и запускается при входе в систему."
