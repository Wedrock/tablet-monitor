#!/bin/zsh
# Compila o APK (Kotlin) e o app do Mac (Swift, universal Intel + Apple Silicon)
# e monta build/TabletMonitor.app.
#   ./build.sh            build para uso próprio
#   ./build.sh --release  também gera build/TabletMonitor.zip (app + install.sh) para distribuir
set -euo pipefail
ROOT="${0:A:h}"
RELEASE=0; [[ "${1:-}" == "--release" ]] && RELEASE=1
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
OVERLAY=()
# O overlay só existe nas Command Line Tools; com o Xcode completo não é necessário.
[[ -f /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap ]] && \
  OVERLAY=(-vfsoverlay build/overlay.yaml -Xcc -ivfsoverlay -Xcc build/overlay.yaml)
for ARCH in x86_64 arm64; do
  swiftc -O -swift-version 5 -target $ARCH-apple-macosx13.0 -sdk "$(xcrun --show-sdk-path)" \
    "${OVERLAY[@]}" \
    -import-objc-header mac/Sources/Bridging/CGVirtualDisplay.h \
    -o build/TabletMonitor-$ARCH mac/Sources/TabletMonitor/*.swift
done
lipo -create -output build/TabletMonitor build/TabletMonitor-x86_64 build/TabletMonitor-arm64

APP="$ROOT/build/TabletMonitor.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/TabletMonitor "$APP/Contents/MacOS/TabletMonitor"
cp mac/Resources/Info.plist "$APP/Contents/Info.plist"
cp "$APK" "$APP/Contents/Resources/TabletMonitor.apk"
# Com o certificado local "TabletMonitor Local Signing" no keychain de login, as
# permissões de Gravação de Tela e Acessibilidade sobrevivem a novos builds.
if (( ! RELEASE )) && security find-identity -p codesigning | grep -q "TabletMonitor Local Signing"; then
  codesign --force --sign "TabletMonitor Local Signing" --identifier dev.tabletmonitor.mac "$APP"
else
  codesign --force --sign - --identifier dev.tabletmonitor.mac "$APP"
fi
echo "==> Pronto: $APP"

if (( RELEASE )); then
  PKG="$ROOT/build/package/TabletMonitor"
  rm -rf "$ROOT/build/package" "$ROOT/build/TabletMonitor.zip"
  mkdir -p "$PKG"
  cp -R "$APP" "$PKG/"
  cp "$ROOT/install.sh" "$PKG/install.sh"
  (cd "$ROOT/build/package" && ditto -c -k --keepParent TabletMonitor "$ROOT/build/TabletMonitor.zip")
  echo "==> Pacote: $ROOT/build/TabletMonitor.zip"
fi
