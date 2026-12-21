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
# FindOpenSSL.cmake in the generator folder. Use that folder directly.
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
  -DCMAKE_MODULE_PATH="$OUTPUT/conan" \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS_VERSION" \
  -DCMAKE_C_COMPILER_TARGET="arm64-apple-ios$MIN_IOS_VERSION" \
  -DCMAKE_CXX_COMPILER_TARGET="arm64-apple-ios$MIN_IOS_VERSION" \
  -DCMAKE_FIND_PACKAGE_PREFER_CONFIG=ON \
  -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF \
  -DCMAKE_INTERPROCEDURAL_OPTIMIZATION_RELEASE=OFF \
  -DPROJECT_VERSION="$PROJECT_VERSION" \
  -DCMAKE_BUILD_TYPE=Release \
  -DENABLE_HARDENING=ON \
  -DOPENSSL_USE_STATIC_LIBS=ON \
  -DBUILD_SHARED_LIBS=OFF

cmake --build "$BUILD_DIR" --target datachannel-java-ios-archive --parallel "${JOBS:-$(sysctl -n hw.ncpu)}"

# The patched JNI CMake must disable IPO/LTO for iOS. LTO object files are
# LLVM bitcode wrappers, not ordinary arm64 Mach-O objects, and cannot be
# packaged as a device static XCFramework with the current Xcode toolchain.
JNI_FLAGS="$BUILD_DIR/CMakeFiles/datachannel-java.dir/flags.make"
test -f "$JNI_FLAGS" || {
  echo "Missing JNI compiler flags: $JNI_FLAGS" >&2
  exit 1
}
if grep -E -- '(^|[[:space:]])-flto([=[:space:]]|$)' "$JNI_FLAGS"; then
  echo "Unexpected LTO flag in iOS JNI build; refusing to package bitcode objects" >&2
  exit 1
fi

ARCHIVE="$BUILD_DIR/lib$FRAMEWORK_NAME.a"
test -s "$ARCHIVE" || {
  echo "Expected static archive was not produced: $ARCHIVE" >&2
  find "$BUILD_DIR" -maxdepth 3 -name '*LibDataChannelJava*' -print >&2
  exit 1
}

echo "Inspecting generated iOS static library"
file "$ARCHIVE"
xcrun ar -t "$ARCHIVE" > "$OUTPUT/archive-members.txt"
test "$(wc -l < "$OUTPUT/archive-members.txt" | tr -d ' ')" -gt 20 || {
  echo "Combined archive contains unexpectedly few object members" >&2
  cat "$OUTPUT/archive-members.txt" >&2
  exit 1
}
grep -E 'srtp' "$OUTPUT/archive-members.txt" >/dev/null || {
  echo "Combined archive is missing libsrtp2 object members" >&2
  exit 1
}
# This is a real native Mach-O archive check. If LLVM bitcode wrapper objects
# remain, lipo fails here, before XCFramework packaging is attempted.
xcrun lipo -info "$ARCHIVE"
xcrun nm -arch arm64 -g "$ARCHIVE" | grep -E '_JNI_OnLoad|_Java_tel_schich_libdatachannel_LibDataChannel_initializeNative'

HEADERS="$OUTPUT/$FRAMEWORK_NAME-headers"
rm -rf "$HEADERS"
mkdir -p "$HEADERS"
# The JNI bridge is consumed by the app linker and Java runtime, not by
# Objective-C/Swift source, so no public C headers are required.

XCFRAMEWORK="$OUTPUT/$FRAMEWORK_NAME.xcframework"
rm -rf "$XCFRAMEWORK"
xcodebuild -create-xcframework \
  -library "$ARCHIVE" \
  -headers "$HEADERS" \
  -output "$XCFRAMEWORK"

test -f "$XCFRAMEWORK/Info.plist"
plutil -lint "$XCFRAMEWORK/Info.plist"
PACKAGED_ARCHIVE="$XCFRAMEWORK/ios-arm64/liblibdatachanneljava.a"
if [ ! -f "$PACKAGED_ARCHIVE" ]; then
  PACKAGED_ARCHIVE="$XCFRAMEWORK/ios-arm64/libLibDataChannelJava.a"
fi
test -s "$PACKAGED_ARCHIVE" || {
  echo "XCFramework does not contain the expected iOS arm64 static library" >&2
  find "$XCFRAMEWORK" -maxdepth 3 -type f -print >&2
  exit 1
}
xcrun lipo -info "$PACKAGED_ARCHIVE"
xcrun nm -arch arm64 -g "$PACKAGED_ARCHIVE" | grep -E '_JNI_OnLoad|_Java_tel_schich_libdatachannel_LibDataChannel_initializeNative'
/usr/libexec/PlistBuddy -c 'Print :AvailableLibraries:0:LibraryIdentifier' "$XCFRAMEWORK/Info.plist"
echo "Built and verified iOS JNI XCFramework: $XCFRAMEWORK"
