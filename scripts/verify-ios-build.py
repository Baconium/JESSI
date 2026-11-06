#!/usr/bin/env python3
"""Fail an iOS build if it loses iOS 14 or the iPhone Duo SDK layout."""

import plistlib
import re
import subprocess
import sys
from pathlib import Path


def version(value):
    parts = tuple(int(part) for part in value.split("."))
    return parts + (0,) * max(0, 3 - len(parts))


def read_plist(bundle):
    with (bundle / "Info.plist").open("rb") as handle:
        return plistlib.load(handle)


def verify(app):
    main = read_plist(app)
    if version(main["MinimumOSVersion"]) > version("14.0"):
        raise ValueError("App minimum OS exceeds iOS 14.0")
    manifest = main.get("UIApplicationSceneManifest", {})
    configs = manifest.get("UISceneConfigurations", {}).get("UIWindowSceneSessionRoleApplication", [])
    if manifest.get("UIApplicationSupportsMultipleScenes") is not False or not any(
        item.get("UISceneDelegateClassName") == "JessiSceneDelegate" for item in configs
    ):
        raise ValueError("App is missing the single-window JessiSceneDelegate configuration")

    frameworks = sorted((app / "Frameworks").glob("*.framework"))
    extensions = sorted((app / "PlugIns").glob("*.appex"))
    required = {"JessiJIT.framework", "JessiWorkerCore.framework", "JITHelper.appex", "JESSIWorker.appex"}
    missing = required - {path.name for path in frameworks + extensions}
    if missing:
        raise ValueError("Missing expected embedded bundles: " + ", ".join(sorted(missing)))

    bundles = [app] + frameworks + extensions
    for bundle in bundles:
        info = read_plist(bundle)
        if bundle in extensions and version(info["MinimumOSVersion"]) > version("14.0"):
            raise ValueError(f"{bundle.name} minimum OS exceeds iOS 14.0")
        executable = bundle / info["CFBundleExecutable"]
        result = subprocess.run(
            ["xcrun", "vtool", "-show-build", str(executable)],
            check=True, text=True, capture_output=True,
        ).stdout
        builds = re.findall(r"\bplatform\s+IOS\s+minos\s+(\S+)\s+sdk\s+(\S+)", result)
        if not builds or len(builds) != result.count("LC_BUILD_VERSION"):
            raise ValueError(f"{executable}: missing or non-iOS build version")
        for minimum, sdk in builds:
            if version(minimum) > version("14.0") or version(sdk) < version("27.1"):
                raise ValueError(f"{executable}: minos {minimum}, SDK {sdk} (expected <=14.0 and >=27.1)")
            print(f"{executable.relative_to(app)}: minos {minimum}, SDK {sdk}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} path/to/JESSI.app")
    try:
        verify(Path(sys.argv[1]))
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"iOS build verification failed: {error}")
