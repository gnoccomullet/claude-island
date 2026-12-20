#!/bin/zsh
# Compila Claude Island y la instala en ~/Applications.
set -euo pipefail
cd "${0:A:h}"
APP="build/Claude Island.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Claude Island</string>
  <key>CFBundleDisplayName</key><string>Claude Island</string>
  <key>CFBundleIdentifier</key><string>local.claude-island</string>
  <key>CFBundleExecutable</key><string>ClaudeIsland</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14 \
  Sources/main.swift -o "$APP/Contents/MacOS/ClaudeIsland"
# Agente del sistema: abre la isla al iniciar sesión y la vuelve a abrir si
# se cierra por un fallo (no si la cierras tú: eso es una salida normal).
mkdir -p "$APP/Contents/Library/LaunchAgents"
cat > "$APP/Contents/Library/LaunchAgents/local.claude-island.agent.plist" <<AGENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.claude-island.agent</string>
  <key>BundleProgram</key><string>Contents/MacOS/ClaudeIsland</string>
  <key>AssociatedBundleIdentifiers</key><array><string>local.claude-island</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict></plist>
AGENT
mkdir -p "$APP/Contents/Resources"
cp Resources/*.png "$APP/Contents/Resources/"
# Firma con un certificado propio y fijo, para que macOS reconozca siempre la
# misma app y conserve el permiso de Accesibilidad entre compilaciones.
if security find-certificate -c "Claude Island Local" >/dev/null 2>&1; then
  codesign --force --sign "Claude Island Local" "$APP"
else
  codesign --force --sign - "$APP"
fi
mkdir -p ~/Applications
# Cierra la isla antes de cambiarla (cambiar una app abierta hace que macOS la mate).
pkill -TERM -x ClaudeIsland 2>/dev/null && sleep 1 || true
rm -rf ~/Applications/"Claude Island.app"
cp -R "$APP" ~/Applications/
echo "Instalada en ~/Applications/Claude Island.app"
