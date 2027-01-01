#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tools/bootstrap.sh
export PATH="$PWD/.build/deps/go/bin:$PWD/.build/deps/mingw/bin:$PATH" GOPATH="$PWD/.build/gopath" GOTOOLCHAIN=local
(
  cd apps/windows-host
  go test -race -count=1 ./internal/...
  GOOS=windows GOARCH=amd64 CGO_ENABLED=1 CC=x86_64-w64-mingw32-clang CXX=x86_64-w64-mingw32-clang++ go vet ./...
)
swiftc -swift-version 5 -target arm64-apple-macosx14.0 apps/mac-client/{RemoteInput,MacInputInjector,TrustStore,Pairing}.swift tests/mac-input/main.swift -o .build/inputcheck
.build/inputcheck
/usr/bin/clang++ -std=c++17 -Wall -Wextra -Werror tests/annexb.cpp -o .build/check-h264
.build/check-h264
echo 'PASS · H.264 sample conversion'
tools/test-native.sh
