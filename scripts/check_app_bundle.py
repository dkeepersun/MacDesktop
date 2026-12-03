"""Check the resources macOS reads from a built app bundle, and with --signed its Sparkle signatures and that no
code in it allows debugging."""

import argparse
import os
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


def code_signature(path: Path) -> tuple[tuple[str, tuple[str, ...]], bool]:
    """Who signed `path` (team, certificate chain or ad hoc) and whether Hardened Runtime is on."""
    details = subprocess.run(["codesign", "--display", "--verbose=4", path], check=True, timeout=30,
                             capture_output=True, text=True).stderr
    team = re.search(r"^TeamIdentifier=(.*)$", details, re.MULTILINE)
    flags = re.search(r"^CodeDirectory .*flags=0x[0-9a-f]+\(([^)]*)\)", details, re.MULTILINE)
    if team is None or flags is None:
        raise ValueError(f"{path} is not signed")
    authorities = re.findall(r"^Authority=(.*)$", details, re.MULTILINE)
    signer = tuple(authorities) or (("adhoc",) if "adhoc" in flags.group(1).split(",") else ())
    return (team.group(1), signer), "runtime" in flags.group(1).split(",")


def check_sparkle_signatures(app: Path) -> None:
    """Sparkle's helpers carry the app's own signature and Hardened Runtime (DKS-503)."""
    app_signer, app_runtime = code_signature(app)
    if not app_runtime:
        raise ValueError(f"{app.name} must be signed with Hardened Runtime")
    sparkle = app / "Contents/Frameworks/Sparkle.framework/Versions/Current"
    for path in (sparkle / "Autoupdate", sparkle / "Updater.app", sparkle):
        signer, runtime = code_signature(path)
        if signer != app_signer:
            raise ValueError(f"{path.relative_to(app)} is signed by {signer}, the app by {app_signer}")
        if not runtime:
            raise ValueError(f"{path.relative_to(app)} must be signed with Hardened Runtime")


DEBUG_ENTITLEMENTS = ("com.apple.security.get-task-allow", "get-task-allow")
MACH_O_MAGIC = {bytes.fromhex(magic) for magic in ("feedface", "feedfacf", "cefaedfe", "cffaedfe", "cafebabe",
                                                    "cafebabf")}


def bundle_code(app: Path) -> list[Path]:
    """The app and every Mach-O file in it (the executables of nested apps and frameworks, helper tools), not
    following symbolic links. Resource bundles without code are not code."""
    code = [app]
    for directory, directories, files in os.walk(app):
        directory = Path(directory)
        directories.sort()
        for name in sorted(files):
            path = directory / name
            if path.is_symlink():
                continue
            with path.open("rb") as file:
                if file.read(4) in MACH_O_MAGIC:
                    code.append(path)
    return code


def check_no_debug_entitlement(app: Path) -> None:
    """No code in the bundle lets another process attach a debugger (DKS-646). Xcode injects get-task-allow
    when it signs for development; notarization rejects it, and it would lend the Host's screen recording and
    accessibility permissions to whoever attaches."""
    app = app.resolve()
    seen = set()
    debuggable = []
    for path in bundle_code(app):
        display = subprocess.run(["codesign", "--display", "--entitlements", "-", "--xml", path],
                                 capture_output=True, timeout=30)
        executable = re.search(rb"^Executable=(.*)$", display.stderr, re.MULTILINE)
        if display.returncode or executable is None:
            raise ValueError(f"cannot read the entitlements of {path.relative_to(app.parent)}: "
                             f"{display.stderr.decode(errors='replace').strip()}")
        executable = Path(executable.group(1).decode()).resolve()
        if executable in seen:
            continue
        seen.add(executable)
        entitlements = plistlib.loads(display.stdout) if display.stdout.strip() else {}
        for key in DEBUG_ENTITLEMENTS:
            if entitlements.get(key):
                debuggable.append(f"  {executable.relative_to(app.parent)}: {key} = {entitlements[key]!r}")
    if debuggable:
        raise ValueError("release code must not allow a debugger to attach (get-task-allow):\n"
                         + "\n".join(debuggable))


def check_app_bundle(app: Path, signed: bool = False) -> None:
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

    for framework in (contents / "Frameworks/WebRTC.framework", contents / "Frameworks/Sparkle.framework"):
        if not framework.is_dir():
            raise ValueError(f"Missing embedded framework: {framework}")
    # Neither app uses App Sandbox, so Sparkle installs without its XPC services (DKS-503).
    sparkle = contents / "Frameworks/Sparkle.framework"
    for path in (sparkle / "XPCServices", sparkle / "Versions/Current/XPCServices"):
        if path.exists() or path.is_symlink():
            raise ValueError(f"Sparkle's XPC services must be removed: {path.relative_to(app)}")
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

    if signed:
        check_sparkle_signatures(app)
        check_no_debug_entitlement(app)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    checks = parser.add_mutually_exclusive_group()
    checks.add_argument("--signed", action="store_true",
                        help="also check the signatures of Sparkle's helpers and that no code allows debugging")
    checks.add_argument("--debug-entitlements", action="store_true",
                        help="only check that no code in the app allows a debugger to attach (get-task-allow)")
    parser.add_argument("app", type=Path)
    arguments = parser.parse_args()
    try:
        if arguments.debug_entitlements:
            check_no_debug_entitlement(arguments.app)
        else:
            check_app_bundle(arguments.app, signed=arguments.signed)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"{arguments.app}: {error}")
