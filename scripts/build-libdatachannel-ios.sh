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

# Conan's CMakeDeps generator emits a lowercase openssl-config.cmake,
# while libsrtp uses find_package(OpenSSL). Provide the canonical CMake
# package name and the imported targets expected by libsrtp.
OPENSSL_CONFIG="$(find "$OUTPUT/conan" -maxdepth 2 -iname 'openssl-config.cmake' -print -quit)"
if [[ -z "$OPENSSL_CONFIG" ]]; then
  echo "Conan did not generate openssl-config.cmake" >&2
  find "$OUTPUT/conan" -maxdepth 3 -type f -print >&2
  exit 1
fi
OPENSSL_CONFIG_DIR="$(dirname "$OPENSSL_CONFIG")"
cat > "$OPENSSL_CONFIG_DIR/OpenSSLConfig.cmake" <<'CMAKE'
include("${CMAKE_CURRENT_LIST_DIR}/openssl-config.cmake")
if(TARGET openssl::openssl)
  if(NOT TARGET OpenSSL::Crypto)
    add_library(OpenSSL::Crypto INTERFACE IMPORTED)
    set_property(TARGET OpenSSL::Crypto PROPERTY INTERFACE_LINK_LIBRARIES openssl::openssl)
  endif()
  if(NOT TARGET OpenSSL::SSL)
    add_library(OpenSSL::SSL INTERFACE IMPORTED)
    set_property(TARGET OpenSSL::SSL PROPERTY INTERFACE_LINK_LIBRARIES openssl::openssl)
  endif()
endif()
set(OpenSSL_FOUND TRUE)
set(OPENSSL_FOUND TRUE)
set(OPENSSL_VERSION "3.6.3")
set(OPENSSL_VERSION_STRING "3.6.3")
CMAKE
cat > "$OPENSSL_CONFIG_DIR/OpenSSLConfigVersion.cmake" <<'CMAKE'
set(PACKAGE_VERSION "3.6.3")
if(PACKAGE_FIND_VERSION VERSION_GREATER PACKAGE_VERSION)
  set(PACKAGE_VERSION_COMPATIBLE FALSE)
else()
  set(PACKAGE_VERSION_COMPATIBLE TRUE)
endif()
set(PACKAGE_VERSION_EXACT FALSE)
if(PACKAGE_FIND_VERSION STREQUAL PACKAGE_VERSION)
  set(PACKAGE_VERSION_EXACT TRUE)
endif()
CMAKE

BUILD_DIR="$OUTPUT/build-ios-arm64"
cmake -S "$SOURCE/jni" -B "$BUILD_DIR" \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_PREFIX_PATH="$OUTPUT/conan" \
  -DOpenSSL_DIR="$OUTPUT/conan" \
  -DZLIB_DIR="$OUTPUT/conan" \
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

FRAMEWORK_DIR="$OUTPUT/$FRAMEWORK_NAME.framework"
rm -rf "$FRAMEWORK_DIR"
mkdir -p "$FRAMEWORK_DIR/Headers"
cp "$BUILD_DIR/$FRAMEWORK_NAME" "$FRAMEWORK_DIR/$FRAMEWORK_NAME"
cat > "$FRAMEWORK_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>$FRAMEWORK_NAME</string>
  <key>CFBundleIdentifier</key><string>tel.schich.libdatachannel.$FRAMEWORK_NAME</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$FRAMEWORK_NAME</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$PROJECT_VERSION</string>
  <key>CFBundleVersion</key><string>$PROJECT_VERSION</string>
  <key>MinimumOSVersion</key><string>$MIN_IOS_VERSION</string>
</dict>
</plist>
EOF

XCFRAMEWORK="$OUTPUT/$FRAMEWORK_NAME.xcframework"
rm -rf "$XCFRAMEWORK"
xcodebuild -create-xcframework -framework "$FRAMEWORK_DIR" -output "$XCFRAMEWORK"

ARCHIVE="$FRAMEWORK_DIR/$FRAMEWORK_NAME"
xcrun nm -g "$ARCHIVE" | grep -E '_JNI_OnLoad|_Java_tel_schich_libdatachannel_LibDataChannel_initializeNative'
test -f "$XCFRAMEWORK/Info.plist"
echo "Built iOS JNI XCFramework: $XCFRAMEWORK"
