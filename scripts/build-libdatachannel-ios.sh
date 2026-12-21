#!/usr/bin/env bash
set -euo pipefail

SOURCE="${1:?usage: build-libdatachannel-ios.sh SOURCE_DIR OUTPUT_DIR}"
OUTPUT="${2:?usage: build-libdatachannel-ios.sh SOURCE_DIR OUTPUT_DIR}"
MIN_IOS_VERSION="${IOS_MIN_VERSION:-15.0}"
PROJECT_VERSION="0.24.6.0"
FRAMEWORK_NAME="LibDataChannelJava"

export CONAN_HOME="$OUTPUT/conan-home"
export CROSS_COMPILE=""
mkdir -p "$OUTPUT"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
  arm64|aarch64) HOST_ARCH=armv8 ;;
  x86_64|amd64) HOST_ARCH=x86_64 ;;
esac

CLANG_VERSION="${CONAN_APPLE_CLANG_VERSION:-17}"
HOST_PROFILE="$OUTPUT/conan-host.profile"
BUILD_PROFILE="$OUTPUT/conan-build.profile"
cat > "$BUILD_PROFILE" <<EOF
[settings]
os=Macos
arch=$HOST_ARCH
compiler=apple-clang
compiler.version=$CLANG_VERSION
compiler.libcxx=libc++
compiler.cppstd=17
build_type=Release
EOF
cat > "$HOST_PROFILE" <<EOF
[settings]
os=iOS
os.version=$MIN_IOS_VERSION
os.sdk=iphoneos
arch=armv8
compiler=apple-clang
compiler.version=$CLANG_VERSION
compiler.libcxx=libc++
compiler.cppstd=17
build_type=Release

[conf]
tools.apple:sdk_path=$SDK_PATH
tools.build:compiler_executables={"c":"/usr/bin/clang","cpp":"/usr/bin/clang++"}
EOF

conan --version
conan install "$SOURCE/jni" \
  -of="$OUTPUT/conan" \
  --profile:host="$HOST_PROFILE" \
  --profile:build="$BUILD_PROFILE" \
  --build=missing \
  -s build_type=Release

# Conan CMakeDeps generates the canonical OpenSSLConfig.cmake and
# FindOpenSSL.cmake in the generator folder. Use that folder directly;
# do not replace its config with a hand-written wrapper.
test -f "$OUTPUT/conan/OpenSSLConfig.cmake" || {
  echo "Conan did not generate OpenSSLConfig.cmake" >&2
  find "$OUTPUT/conan" -maxdepth 3 -type f -print >&2
  exit 1
}

BUILD_DIR="$OUTPUT/build-ios-arm64"
cmake -S "$SOURCE/jni" -B "$BUILD_DIR" \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_PREFIX_PATH="$OUTPUT/conan" \
  -DOpenSSL_DIR="$OUTPUT/conan" \
  -DZLIB_DIR="$OUTPUT/conan" \
  -DCMAKE_MODULE_PATH="$OUTPUT/conan" \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS_VERSION" \
  -DCMAKE_C_COMPILER_TARGET="arm64-apple-ios$MIN_IOS_VERSION" \
  -DCMAKE_CXX_COMPILER_TARGET="arm64-apple-ios$MIN_IOS_VERSION" \
  -DCMAKE_FIND_PACKAGE_PREFER_CONFIG=ON \
  -DPROJECT_VERSION="$PROJECT_VERSION" \
  -DCMAKE_BUILD_TYPE=Release \
  -DENABLE_HARDENING=ON \
  -DOPENSSL_USE_STATIC_LIBS=ON \
  -DBUILD_SHARED_LIBS=OFF

cmake --build "$BUILD_DIR" --target datachannel-java-ios-archive --parallel "${JOBS:-$(sysctl -n hw.ncpu)}"

ARCHIVE="$BUILD_DIR/$FRAMEWORK_NAME"
test -s "$ARCHIVE" || {
  echo "Expected static archive was not produced: $ARCHIVE" >&2
  find "$BUILD_DIR" -maxdepth 3 -name '*LibDataChannelJava*' -print >&2
  exit 1
}

echo "Inspecting generated iOS static library"
file "$ARCHIVE"
xxd -l 16 "$ARCHIVE"
xcrun ar -t "$ARCHIVE" | head -20
# Xcode 27.1 lipo crashes (SIGSEGV) when inspecting this valid archive because
# it contains LLVM bitcode members. Validate the requested arm64 slice with nm;
# create-xcframework performs the authoritative platform/architecture check.
xcrun nm -arch arm64 -g "$ARCHIVE" >/dev/null

HEADERS="$OUTPUT/$FRAMEWORK_NAME-headers"
rm -rf "$HEADERS"
mkdir -p "$HEADERS"
# The application links this archive for its JNI registration symbols and
# does not include libdatachannel headers from Objective-C/Swift sources.
# Keep a real headers directory for create-xcframework's library variant.

XCFRAMEWORK="$OUTPUT/$FRAMEWORK_NAME.xcframework"
rm -rf "$XCFRAMEWORK"
xcodebuild -create-xcframework \
  -library "$ARCHIVE" \
  -headers "$HEADERS" \
  -output "$XCFRAMEWORK"

xcrun nm -g "$ARCHIVE" | grep -E '_JNI_OnLoad|_Java_tel_schich_libdatachannel_LibDataChannel_initializeNative'
test -f "$XCFRAMEWORK/Info.plist"
echo "Built iOS JNI XCFramework: $XCFRAMEWORK"
