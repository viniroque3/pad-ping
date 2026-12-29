#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
APP_DIR="$HOME/.local/share/padping"
BIN_PATH="$HOME/.local/bin/padping"
DESKTOP_FILE="$HOME/.local/share/applications/padping.desktop"

mkdir -p "$APP_DIR" "$HOME/.local/bin" "$HOME/.local/share/applications"
cp "$DIR/padping_linux.py" "$DIR/requirements.txt" "$APP_DIR/"
cp "$ROOT/assets/icon.png" "$APP_DIR/icon.png"

python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install -q -r "$APP_DIR/requirements.txt"

cat > "$BIN_PATH" <<EOF
#!/usr/bin/env bash
exec "$APP_DIR/venv/bin/python" "$APP_DIR/padping_linux.py" "\$@"
EOF
chmod +x "$BIN_PATH"

cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=PadPing
Comment=Controller response time monitor
Exec=$BIN_PATH
Icon=$APP_DIR/icon.png
Terminal=false
Categories=Utility;
EOF

echo "Installed PadPing to $BIN_PATH"
echo "Note: make sure your user is in the 'input' group (sudo usermod -aG input \$USER) if controllers don't show up."
