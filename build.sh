#!/bin/zsh
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="PadPing"
APP_BUNDLE="$DIR/$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS" "$RESOURCES"

if [[ -f "$DIR/Assets/AppIcon.icns" ]]; then
  cp "$DIR/Assets/AppIcon.icns" "$RESOURCES/AppIcon.icns"
fi

echo "Compilando $APP_NAME..."
swiftc -O -parse-as-library \
  -framework SwiftUI -framework AppKit -framework IOKit -framework IOBluetooth \
  -framework GameController -framework ServiceManagement -framework Combine \
  "$DIR/PadPingApp.swift" -o "$MACOS/$APP_NAME"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDisplayName</key>
  <string>PadPing</string>
  <key>CFBundleExecutable</key>
  <string>PadPing</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>local.padping.menubar</string>
  <key>CFBundleName</key>
  <string>PadPing</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>Usado para acompanhar a qualidade do sinal do seu controle conectado por Bluetooth.</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP_BUNDLE"

if [[ "${1:-}" == "--install" ]]; then
  rm -rf "/Applications/$APP_NAME.app"
  cp -R "$APP_BUNDLE" "/Applications/$APP_NAME.app"
  echo "Instalado em /Applications/$APP_NAME.app"
else
  echo "Gerado em $APP_BUNDLE"
fi
