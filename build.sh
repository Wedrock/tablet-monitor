#!/bin/zsh
# Compila o APK (Kotlin) e o app do Mac (Swift) e monta build/TabletMonitor.app
set -euo pipefail
ROOT="${0:A:h}"
export JAVA_HOME="${JAVA_HOME:-$HOME/.local/jdk/jdk-17.0.21.1+2/Contents/Home}"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"

echo "==> APK Android"
cd "$ROOT/android"
echo "sdk.dir=$ANDROID_HOME" > local.properties
if [[ -x "$HOME/.local/gradle-8.7/bin/gradle" ]]; then GRADLE="$HOME/.local/gradle-8.7/bin/gradle"; else GRADLE="./gradlew"; fi
"$GRADLE" --no-daemon -q assembleRelease
APK="$ROOT/android/app/build/outputs/apk/release/app-release.apk"

echo "==> App do Mac"
cd "$ROOT"
mkdir -p build
# Overlay que contorna o bug das Command Line Tools 16 (SwiftBridging duplicado).
sed "s#__ROOT__#$ROOT#" mac/toolchain-fix/overlay.yaml.in > build/overlay.yaml
swiftc -O -swift-version 5 -target x86_64-apple-macosx13.0 -sdk "$(xcrun --show-sdk-path)" \
  -vfsoverlay build/overlay.yaml -Xcc -ivfsoverlay -Xcc build/overlay.yaml \
  -import-objc-header mac/Sources/Bridging/CGVirtualDisplay.h \
  -o build/TabletMonitor mac/Sources/TabletMonitor/*.swift

APP="$ROOT/build/TabletMonitor.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/TabletMonitor "$APP/Contents/MacOS/TabletMonitor"
cp mac/Resources/Info.plist "$APP/Contents/Info.plist"
cp "$APK" "$APP/Contents/Resources/TabletMonitor.apk"
# Com o certificado local "TabletMonitor Local Signing" no keychain de login, as
# permissões de Gravação de Tela e Acessibilidade sobrevivem a novos builds.
if security find-identity -p codesigning | grep -q "TabletMonitor Local Signing"; then
  codesign --force --sign "TabletMonitor Local Signing" --identifier dev.tabletmonitor.mac "$APP"
else
  codesign --force --sign - --identifier dev.tabletmonitor.mac "$APP"
fi
echo "==> Pronto: $APP"
