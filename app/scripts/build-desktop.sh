#!/bin/sh
# Builds the desktop app with its engine: scripts/build-desktop.sh linux|windows|macos VERSION
set -eu
os=$1
version=${2:-dev}
root=$(cd "$(dirname "$0")/.." && pwd)
ext=""
arch=amd64
goos=$os
case "$os" in
  windows) ext=.exe ;;
  macos)
    goos=darwin
    arch=$(go env GOARCH)
    case "$arch" in
      amd64 | arm64) ;;
      *) echo "macos needs GOARCH amd64 or arm64, got $arch" >&2; exit 1 ;;
    esac
    ;;
esac
# --split-debug-info: the Dart code's symbols go to app/build/symbols instead of into the app
# (about 20% smaller); `flutter symbolize` turns a crash's stack back into names with them.
(cd "$root/app" && flutter build "$os" --release --build-name="${version#v}" --split-debug-info=build/symbols)
case "$os" in
  linux) out="$root/app/build/linux/x64/release/bundle" ;;
  windows) out="$root/app/build/windows/x64/runner/Release" ;;
  macos) out="$root/app/build/macos/Build/Products/Release/xtune.app/Contents/MacOS" ;;
  *) echo "usage: build-desktop.sh linux|windows|macos VERSION" >&2; exit 1 ;;
esac
(cd "$root/core" && CGO_ENABLED=0 GOOS="$goos" GOARCH="$arch" go build -trimpath \
  -ldflags "-s -w -X github.com/chethober/xtune/app/core.Version=$version -X github.com/chethober/xtune/app/core.CommunityURL=${COMMUNITY_URL:-}" -o "$out/xtune-core$ext" ./cmd/xtune-core)
"$root/scripts/fetch-geo.sh" "$out"
echo "$out"
