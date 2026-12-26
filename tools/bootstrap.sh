#!/bin/bash
# Fetch pinned build tools into the checkout only.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)-$(uname -m)" == Darwin-arm64 ]] || { echo 'Build on Apple Silicon macOS.' >&2; exit 1; }
mkdir -p .build/deps
cd .build/deps
fetch() {
  local file="$1" url="$2" digest="$3"
  if [[ ! -f "$file" ]]; then
    curl --proto '=https' --proto-redir '=https' --retry 3 -fL "$url" -o "$file.tmp"
    printf '%s  %s\n' "$digest" "$file.tmp" | shasum -a 256 --check
    mv "$file.tmp" "$file"
  else
    printf '%s  %s\n' "$digest" "$file" | shasum -a 256 --check
  fi
}
fetch go.tar.gz https://go.dev/dl/go1.26.12.darwin-arm64.tar.gz 8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d
fetch llvm.tar.xz https://github.com/mstorsjo/llvm-mingw/releases/download/20261215/llvm-mingw-20261215-ucrt-macos-universal.tar.xz b4351e7d29b9b0a706802a29e9006b0c617e06608d8d781d521d463c783bf46c
fetch rtc.zip https://github.com/stasel/WebRTC/releases/download/159.0.0/WebRTC-M159.xcframework.zip 34c3be7fbb40818e1f56215d58998811771692c8324d4583a1237ecc6fbaffa7
fetch opus.tar.gz https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz 65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1
[[ -x go/bin/go ]] || tar -xzf go.tar.gz
if [[ ! -x mingw/bin/x86_64-w64-mingw32-clang++ ]]; then
  mkdir -p mingw
  tar -xf llvm.tar.xz -C mingw --strip-components=1
fi
[[ -f WebRTC.xcframework/macos-x86_64_arm64/WebRTC.framework/WebRTC ]] || unzip -oq rtc.zip
[[ -f opus-1.5.2/configure ]] || tar -xzf opus.tar.gz
export PATH="$PWD/mingw/bin:$PWD/go/bin:$PATH"
if [[ ! -s opus-1.5.2/.libs/libopus.a ]]; then
  (
    cd opus-1.5.2
    ./configure --host=x86_64-w64-mingw32 --disable-shared --enable-static --disable-doc --disable-extra-programs --disable-asm CC=x86_64-w64-mingw32-clang
    make -j6
    if [[ -s .libs/libopus.lib ]]; then cp .libs/libopus.lib .libs/libopus.a; fi
    test -s .libs/libopus.a
  ) > ../opus.log
fi
cd ../..
export GOPATH="$PWD/.build/gopath" GOTOOLCHAIN=local
cd apps/windows-host
go mod download
go mod verify
