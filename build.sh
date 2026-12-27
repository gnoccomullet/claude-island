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
# Optimizada para ocupar poco, sin código sin usar ni símbolos.
swiftc -Osize -wmo -swift-version 5 -parse-as-library -target arm64-apple-macos14 \
  -Xlinker -dead_strip -Xlinker -no_exported_symbols \
  Sources/*.swift -o "$APP/Contents/MacOS/ClaudeIsland"
strip "$APP/Contents/MacOS/ClaudeIsland"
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
mv "$APP" ~/Applications/
rm -rf build
# Carga el agente de inicio (~/Library/LaunchAgents), que abre la isla al momento,
# al iniciar sesión y otra vez si se cierra por un fallo.
~/Applications/"Claude Island.app"/Contents/MacOS/ClaudeIsland login-refresh || true
echo "Instalada en ~/Applications/Claude Island.app"
