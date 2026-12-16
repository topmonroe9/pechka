#!/bin/zsh
# Убирает Печку из автозапуска и из ~/Applications.
set -uo pipefail
launchctl bootout "gui/$(id -u)/local.pechka" 2>/dev/null
pkill -f 'Печка.app/Contents/MacOS/Pechka' 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/local.pechka.plist"
rm -rf "$HOME/Applications/Печка.app"
echo "Печка удалена."
