"""Check the resources macOS reads from a built app bundle."""

import plistlib
import re
import subprocess
import sys
from pathlib import Path


# The installed app names (DKS-506). The bundle IDs never change: privacy permissions and the login item follow them.
BUNDLE_IDENTIFIERS = {
    "MacDesktop Host": "com.dkeepersun.macdesktop.host",
    "MacDesktop Controller": "com.dkeepersun.macdesktop.controller",
}


def check_app_bundle(app: Path) -> None:
    name = app.stem
    if name not in BUNDLE_IDENTIFIERS:
        raise ValueError(f"app must be named one of {sorted(BUNDLE_IDENTIFIERS)}")
    contents = app / "Contents"
    with (contents / "Info.plist").open("rb") as file:
        info = plistlib.load(file)
    if info.get("CFBundleIdentifier") != BUNDLE_IDENTIFIERS[name]:
        raise ValueError(f"CFBundleIdentifier must be {BUNDLE_IDENTIFIERS[name]}")
    if info.get("CFBundleName") != name:
        raise ValueError(f"CFBundleName in Info.plist must be {name}")
    if info.get("CFBundleDevelopmentRegion") != "zh-Hans":
        raise ValueError("CFBundleDevelopmentRegion must be zh-Hans")
    localizations = info.get("CFBundleLocalizations")
    if not isinstance(localizations, list) or "zh-Hans" not in localizations:
        raise ValueError("CFBundleLocalizations must declare zh-Hans")
    if info.get("CFBundleDisplayName") != name:
        raise ValueError(f"CFBundleDisplayName in Info.plist must be {name}")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", info.get("CFBundleShortVersionString", "")):
        raise ValueError("CFBundleShortVersionString must be a three-part release version")
    if not re.fullmatch(r"[1-9][0-9]*", info.get("CFBundleVersion", "")):
        raise ValueError("CFBundleVersion must be a positive build number")

    framework = contents / "Frameworks/WebRTC.framework"
    if not framework.is_dir():
        raise ValueError(f"Missing embedded framework: {framework}")
    executable = contents / "MacOS" / info["CFBundleExecutable"]
    load_commands = subprocess.check_output(["otool", "-l", executable], text=True)
    rpath = "@executable_path/../Frameworks"
    if not re.search(rf"(?m)^\s*cmd LC_RPATH\n\s*cmdsize \d+\n\s*path {re.escape(rpath)} \(offset \d+\)$",
                     load_commands):
        raise ValueError(f"Missing LC_RPATH {rpath} in {executable}")

    strings_path = contents / "Resources/zh-Hans.lproj/InfoPlist.strings"
    strings = plistlib.loads(subprocess.check_output([
        "plutil", "-convert", "xml1", "-o", "-", str(strings_path),
    ]))
    for key in ("CFBundleName", "CFBundleDisplayName"):
        if strings.get(key) != name:
            raise ValueError(f"{key} in {strings_path.name} must be {name}")

    if info.get("CFBundleIconFile") not in ("AppIcon", "AppIcon.icns"):
        raise ValueError("CFBundleIconFile must name AppIcon")
    icon = contents / "Resources/AppIcon.icns"
    with icon.open("rb") as file:
        if file.read(4) != b"icns":
            raise ValueError(f"{icon.name} is not an ICNS image")


if __name__ == "__main__":
    app = Path(sys.argv[1])
    try:
        check_app_bundle(app)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"{app}: {error}")
