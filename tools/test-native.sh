#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$PWD/.build/deps/go/bin:$PATH" GOPATH="$PWD/.build/gopath"
export FRAMEDESK_FIXTURE="$(mktemp -d "$PWD/.build/probe.XXXXXX")"
dir="$FRAMEDESK_FIXTURE"
trap 'rm -rf "$dir"' EXIT
rtc="$PWD/.build/deps/WebRTC.xcframework/macos-x86_64_arm64"
sed '/^func decode/,$d' tools/mac-media-probe.swift > "$dir/Source.swift"
swiftc -swift-version 5 -target arm64-apple-macosx14.0 -F "$rtc" -framework WebRTC -Xlinker -rpath -Xlinker "$rtc" apps/mac-client/{TrustStore,Pairing,RemoteInput,VideoPlane,MacInputInjector,MacCapture,MacHost,Session,Brand,Model,Home,Workspace}.swift "$dir/Source.swift" tests/mac/main.swift -o "$dir/client"
"$dir/client" "$dir" prepare
for mode in live wrong deny watch timeout switch trust; do
echo "Native test $mode"
export FRAMEDESK_MODE="$mode"
rm -rf "$dir/invite" "$dir/digits" "$dir/ended" "$dir/revoked" "$dir/host-state" "$dir/mac-state"
(cd apps/windows-host; go test -v -run '^TestNativePeer$' -count=1 ./internal/link) &
server=$!
for ((i=0;i<400;i++)); do
  if [[ -s "$dir/invite" ]]; then break; fi
  sleep .1
done
test -s "$dir/invite"
rc=0
"$dir/client" "$dir" || rc=$?
wait "$server"
if [[ $rc -ne 0 ]]; then exit "$rc"; fi
done
