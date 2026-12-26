#!/usr/bin/env bash
# this shits vibecoded as fuck lmao
set -euo pipefail

fail() {
  echo "iOS build verification failed: $*" >&2
  exit 1
}

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 path/to/JESSI.app" >&2
  exit 1
fi

APP="${1%/}"
PLIST_BUDDY=/usr/libexec/PlistBuddy

plist_get() {
  "$PLIST_BUDDY" -c "Print :$2" "$1/Info.plist" 2>/dev/null
}

version_at_most_14() {
  awk -v v="$1" 'BEGIN {
    if (v !~ /^[0-9]+(\.[0-9]+)*$/) exit 1
    n = split(v, p, ".")
    if (p[1] + 0 > 14) exit 1
    if (p[1] + 0 < 14) exit 0
    for (i = 2; i <= n; i++) if (p[i] + 0 > 0) exit 1
  }'
}

minimum=$(plist_get "$APP" MinimumOSVersion) || fail "unable to read minimum version"
version_at_most_14 "$minimum" || fail "minimum version greater than 14.0: $minimum"
manifest=UIApplicationSceneManifest
multiple=$(plist_get "$APP" "${manifest}:UIApplicationSupportsMultipleScenes") || fail "missing scene manifest"
[[ "$multiple" == "false" ]] || fail "multiple scenes detected :("
scene_path="${manifest}:UISceneConfigurations:UIWindowSceneSessionRoleApplication"
scene_found=0
index=0
while plist_get "$APP" "$scene_path:$index" >/dev/null; do
  delegate=$(plist_get "$APP" "$scene_path:$index:UISceneDelegateClassName" || true)
  if [[ "$delegate" == "JessiSceneDelegate" ]]; then
    scene_found=1
    break
  fi
  index=$((index + 1))
done
[[ "$scene_found" == "1" ]] || fail "app missing jessiscenedelegate configuration"

for required in \
  "$APP/Frameworks/JessiJIT.framework" \
  "$APP/Frameworks/JessiWorkerCore.framework" \
  "$APP/PlugIns/JITHelper.appex" \
  "$APP/PlugIns/JESSIWorker.appex"; do
  [[ -d "$required" ]] || fail "missing embedded bundle: $required"
done

for bundle in "$APP" "$APP"/Frameworks/*.framework "$APP"/PlugIns/*.appex; do
  [[ -d "$bundle" ]] || continue
  case "$bundle" in
    *.appex)
      minimum=$(plist_get "$bundle" MinimumOSVersion) || fail "unable to read minimum OS: $bundle"
      version_at_most_14 "$minimum" || fail "$bundle minimum version greater than 14.0: $minimum"
      ;;
  esac
  executable=$(plist_get "$bundle" CFBundleExecutable) || fail "unable to read executable name: $bundle"
  binary="$bundle/$executable"
  symbols=$(xcrun nm -m -u "$binary") || fail "unable to inspect imports: $binary"
  if grep -E '\(undefined\) external _SecTrustCopyCertificateChain( |$)' <<< "$symbols" >/dev/null; then
    fail "$binary imports the iOS 15-only SecTrustCopyCertificateChain; rebuild the tunnel with trust_ios.c"
  fi
  output=$(xcrun vtool -show-build "$binary") || fail "unable to inspect build: $binary"
  printf '%s\n' "$output" | awk -v name="${binary#"$APP"/}" '
    function version_cmp(a, b,    n, m, aa, bb, i, av, bv) {
      if (a !~ /^[0-9]+(\.[0-9]+)*$/ || b !~ /^[0-9]+(\.[0-9]+)*$/) return 2
      n = split(a, aa, "."); m = split(b, bb, ".")
      for (i = 1; i <= n || i <= m; i++) {
        av = aa[i] + 0; bv = bb[i] + 0
        if (av < bv) return -1
        if (av > bv) return 1
      }
      return 0
    }
    function check() {
      if (!active) return
      if (platform != "IOS" || minimum == "" || sdk == "") {
        print "verification failed: " name ": improper build version" > "/dev/stderr"
        bad = 1
      } else if (version_cmp(minimum, "14.0") > 0 || version_cmp(sdk, "27.1") == 2 || version_cmp(sdk, "27.1") < 0) {
        print "verification failed: " name ": minos " minimum ", SDK " sdk " (expected 14.0 and >=27.1)" > "/dev/stderr"
        bad = 1
      } else {
        print name ": minos " minimum ", SDK " sdk
      }
      active = 0
    }
    /^Load command / { check() }
    $1 == "cmd" && $2 == "LC_BUILD_VERSION" {
      active = 1; count++; platform = ""; minimum = ""; sdk = ""
    }
    active && $1 == "platform" { platform = $2 }
    active && $1 == "minos" { minimum = $2 }
    active && $1 == "sdk" { sdk = $2 }
    END {
      check()
      if (!count) {
        print "verification failed: " name ": missing build version" > "/dev/stderr"
        bad = 1
      }
      if (bad) exit 1
    }
  '
done
