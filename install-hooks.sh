#!/bin/zsh
# Añade los hooks de Claude Island a ~/.claude/settings.json (con copia de seguridad).
set -euo pipefail
SETTINGS=~/.claude/settings.json
BIN="$HOME/Applications/Claude Island.app/Contents/MacOS/ClaudeIsland"
CMD="'$BIN' hook 2>/dev/null; exit 0"
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
cp "$SETTINGS" "$SETTINGS.claude-island-backup"
jq --arg cmd "$CMD" --arg bin "$BIN" '
  .hooks //= {} |
  reduce ("SessionStart","UserPromptSubmit","PreToolUse","PermissionRequest","Notification","PostToolUse","PostToolUseFailure","Stop","StopFailure","SessionEnd") as $e (.;
    .hooks[$e] = ((.hooks[$e] // []) | map(select((.hooks // []) | all(.command | contains("ClaudeIsland") | not))))
      + [{"hooks": [{"type": "command", "command": $cmd, "timeout": (if $e == "PermissionRequest" then 120 else 5 end)}]}])

  | if (.statusLine == null) or ((.statusLine.command // "") | contains("ClaudeIsland"))
    then .statusLine = {"type": "command", "command": ("\u0027" + $bin + "\u0027 statusline")}
    else . end
' "$SETTINGS.claude-island-backup" > "$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"
echo "Hooks instalados. Copia de seguridad: $SETTINGS.claude-island-backup"
