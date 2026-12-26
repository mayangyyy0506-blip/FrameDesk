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
app="$stage/FrameDesk.app"
content="$app/Contents"
framework="$content/Frameworks/WebRTC.framework"
win="$stage/FrameDesk-Windows-x64"
mkdir -p "$content"/{MacOS,Resources,Frameworks} "$win"
swiftc -target arm64-apple-macosx14.0 apps/mac-client/Brand.swift tools/icon/main.swift -o "$stage/icon"
"$stage/icon" "$stage"
iconutil -c icns "$stage/FrameDesk.iconset" -o "$content/Resources/FrameDesk.icns"
cp apps/mac-client/Info.plist "$content/"
plutil -lint "$content/Info.plist"
cp "$deps/WebRTC.xcframework/LICENSE" "$content/Resources/WebRTC-LICENSE.txt"
ditto --norsrc "$rtc/WebRTC.framework" "$framework"
rm -rf "$framework"/{Headers,Modules,Versions/A/Headers,Versions/A/Modules}
lipo "$framework/Versions/A/WebRTC" -thin arm64 -output "$stage/WebRTC"
mv "$stage/WebRTC" "$framework/Versions/A/WebRTC"
chmod +x "$framework/Versions/A/WebRTC"
swiftc -swift-version 5 -target arm64-apple-macosx14.0 -O -F "$rtc" -framework WebRTC \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks apps/mac-client/*.swift -o "$content/MacOS/FrameDesk"
codesign --force --sign - --timestamp=none "$framework"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --deep --strict --verbose=2 "$app"
ditto -c -k --keepParent --norsrc "$app" "$stage/FrameDesk-Mac-arm64.zip"

cp apps/windows-host/resources/FrameDesk.{manifest,rc} "$stage/"
(cd "$stage"; x86_64-w64-mingw32-windres FrameDesk.rc -O coff -o "$syso")
(
  export GOOS=windows GOARCH=amd64 CGO_ENABLED=1 CC=x86_64-w64-mingw32-clang CXX=x86_64-w64-mingw32-clang++
  cd apps/windows-host
  go build -trimpath -buildvcs=false -ldflags '-H=windowsgui -s -w -extldflags=-static' -o "$win/FrameDesk-Host.exe" .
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
llvm-objdump -p "$win/FrameDesk-Host.exe" > "$root/.build/host-pe.txt"
grep 'DLL Name:' "$root/.build/host-pe.txt"
ditto -c -k --keepParent --norsrc "$win" "$stage/FrameDesk-Windows-x64.zip"
for name in FrameDesk-Mac-arm64.zip FrameDesk-Windows-x64.zip; do
  unzip -tq "$stage/$name"
  mv -f "$stage/$name" dist/
done
if [[ -e dist/FrameDesk.app ]]; then mv dist/FrameDesk.app "$stage/old.app"; fi
mv "$app" dist/
cp "$win/FrameDesk-Host.exe" dist/
(cd dist; shasum -a 256 FrameDesk-Host.exe FrameDesk-{Mac-arm64,Windows-x64}.zip > SHA256SUMS; shasum -a 256 -c SHA256SUMS)
