#!/bin/zsh
# Quita los hooks de Claude Island y la app.
set -euo pipefail
SETTINGS=~/.claude/settings.json
jq '.hooks |= (with_entries(.value |= map(select((.hooks // []) | all(.command | contains("ClaudeIsland") | not)))) | with_entries(select(.value | length > 0))) | if ((.statusLine.command // "") | contains("ClaudeIsland")) then del(.statusLine) else . end' \
  "$SETTINGS" > "$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"
launchctl bootout "gui/$(id -u)/local.claude-island" 2>/dev/null || true
rm -f ~/Library/LaunchAgents/local.claude-island.plist
pkill -x ClaudeIsland || true
rm -rf ~/Applications/"Claude Island.app" ~/Library/Application\ Support/ClaudeIsland
echo "Claude Island desinstalada."
