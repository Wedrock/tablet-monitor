#!/bin/zsh
# Instala o app em ~/Applications, configura para abrir no login e instala o APK no tablet.
set -euo pipefail
ROOT="${0:A:h}"
# Funciona tanto no projeto (build/TabletMonitor.app) quanto no zip da Release (app ao lado do script).
if [[ -d "$ROOT/TabletMonitor.app" ]]; then SRC="$ROOT/TabletMonitor.app"; else SRC="$ROOT/build/TabletMonitor.app"; fi
DEST="$HOME/Applications/TabletMonitor.app"
LABEL="dev.tabletmonitor.mac"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
ADB=""
for c in "${ANDROID_HOME:-/nonexistent}/platform-tools/adb" "$HOME/Library/Android/sdk/platform-tools/adb" \
         /opt/homebrew/bin/adb /usr/local/bin/adb; do
  if [[ -x "$c" ]]; then ADB="$c"; break; fi
done

[[ -d "$SRC" ]] || { echo "Rode ./build.sh antes."; exit 1; }

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -x TabletMonitor 2>/dev/null || true

mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$DEST"
cp -R "$SRC" "$DEST"
# Baixado da internet, o app vem com a marca de quarentena e o macOS se recusa a abri-lo
# (não é assinado pela Apple). Tirar a marca aqui evita o aviso "app danificado".
xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array><string>$DEST/Contents/MacOS/TabletMonitor</string></array>
    <key>RunAtLoad</key><true/>
    <!-- Reabre se travar; não reabre se você escolher "Sair" no menu. -->
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>ProcessType</key><string>Interactive</string>
    <key>StandardErrorPath</key><string>/tmp/tabletmonitor.log</string>
</dict>
</plist>
PLIST

launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "App do Mac instalado e iniciado (abre sozinho a cada login)."

if [[ -z "$ADB" ]]; then
  echo "Aviso: adb não encontrado. Instale com: brew install --cask android-platform-tools"
elif "$ADB" get-state >/dev/null 2>&1; then
  "$ADB" install -r "$DEST/Contents/Resources/TabletMonitor.apk"
  echo "APK instalado no tablet."
fi
