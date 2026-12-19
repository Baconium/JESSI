#!/bin/bash
set -eu
cd "$(dirname "$0")"
mkdir -p build
export GOOS=ios GOARCH=arm64 CGO_ENABLED=1
export CC="$(xcrun --sdk iphoneos -f clang)"
export CGO_CFLAGS="-isysroot $(xcrun --sdk iphoneos --show-sdk-path) -arch arm64 -miphoneos-version-min=14.0"
export CGO_LDFLAGS="$CGO_CFLAGS"
go build -trimpath -buildmode=c-archive -o build/libJessiTunnel.a .
