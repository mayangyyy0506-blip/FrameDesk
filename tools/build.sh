#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
tools/bootstrap.sh
mkdir -p dist
stage="$(mktemp -d "$root/.build/export.XXXXXX")"
syso="$root/apps/windows-host/framedesk_windows_amd64.syso"
trap 'rm -rf "$stage"; rm -f "$syso"' EXIT
export PATH="$root/.build/deps/go/bin:$root/.build/deps/mingw/bin:$PATH" GOPATH="$root/.build/gopath" GOTOOLCHAIN=local
deps="$root/.build/deps"
rtc="$deps/WebRTC.xcframework/macos-x86_64_arm64"
app="$stage/璐线.app"
content="$app/Contents"
framework="$content/Frameworks/WebRTC.framework"
win="$stage/LuXian-Windows-x64"
mkdir -p "$content"/{MacOS,Resources/mobile,Frameworks} "$win"
cp tools/icon/brand-icon.png "$content/Resources/LuXian-brand.png"
cp apps/mobile-web/{index.html,manifest.webmanifest,icon.png,icon.svg} "$content/Resources/mobile/"
cp apps/mobile-web/{index.html,manifest.webmanifest,icon.png,icon.svg} apps/windows-host/internal/link/mobile_assets/
if [[ -d apps/harmony-client/entry/src/main/resources/rawfile/mobile ]]; then
  cp apps/mobile-web/{index.html,manifest.webmanifest,icon.png,icon.svg} apps/harmony-client/entry/src/main/resources/rawfile/mobile/
fi
swiftc -target arm64-apple-macosx14.0 apps/mac-client/Brand.swift tools/icon/main.swift -o "$stage/icon"
"$stage/icon" "$stage"
iconutil -c icns "$stage/FrameDesk.iconset" -o "$content/Resources/LuXian.icns"
cp apps/mac-client/Info.plist "$content/"
plutil -lint "$content/Info.plist"
cp "$deps/WebRTC.xcframework/LICENSE" "$content/Resources/WebRTC-LICENSE.txt"
ditto --norsrc "$rtc/WebRTC.framework" "$framework"
rm -rf "$framework"/{Headers,Modules,Versions/A/Headers,Versions/A/Modules}
lipo "$framework/Versions/A/WebRTC" -thin arm64 -output "$stage/WebRTC"
mv "$stage/WebRTC" "$framework/Versions/A/WebRTC"
chmod +x "$framework/Versions/A/WebRTC"
swiftc -swift-version 5 -target arm64-apple-macosx14.0 -O -F "$rtc" -framework WebRTC \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks apps/mac-client/*.swift -o "$content/MacOS/LuXian"
SIGN_ID="${LUXIAN_SIGN_ID:-}"
SIGN_ARGS=()
LOCAL_KC="$HOME/Library/Application Support/LuXian/signing.keychain-db"
LOCAL_PW="$HOME/Library/Application Support/LuXian/signing.pass"
if [[ -z "$SIGN_ID" && -f "$LOCAL_KC" && -f "$LOCAL_PW" ]]; then
  security unlock-keychain -p "$(cat "$LOCAL_PW")" "$LOCAL_KC" >/dev/null 2>&1 || true
  SIGN_ID="LuXian Local Dev Signing"
  SIGN_ARGS=(--keychain "$LOCAL_KC")
elif [[ -z "$SIGN_ID" ]]; then
  SIGN_ID="-"
fi
echo "Signing 璐线.app with identity: $SIGN_ID"
codesign --force "${SIGN_ARGS[@]}" --sign "$SIGN_ID" --timestamp=none "$framework"
codesign --force "${SIGN_ARGS[@]}" --sign "$SIGN_ID" --timestamp=none "$app"
codesign --verify --deep --strict --verbose=2 "$app"
ditto -c -k --keepParent --norsrc "$app" "$stage/LuXian-Mac-arm64.zip"

cp apps/windows-host/resources/FrameDesk.{manifest,rc} "$stage/"
(cd "$stage"; x86_64-w64-mingw32-windres FrameDesk.rc -O coff -o "$syso")
(
  export GOOS=windows GOARCH=amd64 CGO_ENABLED=1 CC=x86_64-w64-mingw32-clang CXX=x86_64-w64-mingw32-clang++
  cd apps/windows-host
  go build -trimpath -buildvcs=false -ldflags '-H=windowsgui -s -w -extldflags=-static' -o "$win/LuXian.exe" .
  go list -deps -f '{{with .Module}}{{if not .Main}}{{.Path}}|{{.Version}}|{{.Dir}}{{end}}{{end}}' . | LC_ALL=C sort -u > "$stage/modules.txt"
)
{
  for name in go/LICENSE mingw/LICENSE.TXT opus-1.5.2/COPYING; do
    printf '\n==== %s ====\n' "$name"
    cat "$deps/$name"
  done
  while IFS='|' read -r module version dir; do
    printf '\n==== %s %s ====\n' "$module" "$version"
    cat "$dir/LICENSE"
  done < "$stage/modules.txt"
} > "$win/THIRD-PARTY.txt"
printf '\357\273\277' > "$win/Readme.txt"
sed 's/$/'$'\\r''/' apps/windows-host/resources/Readme.txt >> "$win/Readme.txt"
llvm-objdump -p "$win/LuXian.exe" > "$root/.build/host-pe.txt"
grep 'DLL Name:' "$root/.build/host-pe.txt"
ditto -c -k --keepParent --norsrc "$win" "$stage/LuXian-Windows-x64.zip"
cp -R apps/harmony-client "$stage/LuXian-HarmonyOS-NEXT"
ditto -c -k --keepParent --norsrc "$stage/LuXian-HarmonyOS-NEXT" "$stage/LuXian-HarmonyOS-NEXT.zip"
for name in LuXian-Mac-arm64.zip LuXian-Windows-x64.zip LuXian-HarmonyOS-NEXT.zip; do
  unzip -tq "$stage/$name"
  mv -f "$stage/$name" dist/
done
# Never move or delete the bundle of a running host: macOS can no longer
# resolve its audit token for ScreenCaptureKit, even with the same signer.
# The release zip above always contains the new app, independently of installation.
if [[ -e dist/璐线.app ]] && { /usr/sbin/lsof -t "$root/dist/璐线.app/Contents/MacOS/LuXian" >/dev/null 2>&1 || /usr/bin/pgrep -x LuXian >/dev/null; }; then
  echo '璐线正在运行，保留当前应用。新版本已打包到 dist/LuXian-Mac-arm64.zip，请退出璐线后再替换。'
else
  if [[ -e dist/璐线.app ]]; then mv dist/璐线.app "$stage/old.app"; fi
  mv "$app" dist/
fi
cp "$win/LuXian.exe" dist/
(cd dist; shasum -a 256 LuXian.exe LuXian-{Mac-arm64,Windows-x64,HarmonyOS-NEXT}.zip > SHA256SUMS; shasum -a 256 -c SHA256SUMS)
