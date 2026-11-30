"""Fake Xcode, signing, notarization, disk image and installer tools for test_package and test_release.

Every call is appended to calls.jsonl in TEST_ROOT. The fakes write inspectable artifacts:
- a component or product .pkg is a JSON description of what pkgbuild/productbuild received;
- a disk image names the directory that holds the volume's files (TEST_ROOT/<app>-volume).
Environment switches:
  TEST_IDENTITIES      "application,installer" (default), "application", "installer" or "" (none)
  TEST_PROFILE_MISSING notarytool history fails
  TEST_NOTARY_STATUS   status that notarytool submit reports (default Accepted)
  TEST_SPCTL_REJECT    spctl rejects everything
  TEST_AUTHORITY       signing authority that codesign --display reports
  TEST_NO_RUNTIME      the app lacks the Hardened Runtime
  TEST_FRAMEWORK_TEAM  team that signed the embedded WebRTC.framework
  TEST_CONTROLLER_VERSION  version of the Controller app that xcodebuild builds
  TEST_INTERRUPT_ATTACH    hdiutil attach sends SIGTERM to its parent
"""

from pathlib import Path

NAMES = ("xcodebuild", "security", "git", "date", "codesign", "go", "hdiutil", "stat", "xcrun",
         "pkgbuild", "productbuild", "productsign", "spctl")
TEAM = "TESTTEAM01"
APPLICATION = f"Developer ID Application: Test ({TEAM})"
INSTALLER = f"Developer ID Installer: Test ({TEAM})"


def install(directory, python):
    """Put the fake tools first on a PATH made of directory."""
    directory.mkdir(parents=True, exist_ok=True)
    tool = directory / "release-test-tool"
    tool.write_text(f"#!{python}\n" + SOURCE)
    tool.chmod(0o755)
    for name in NAMES:
        (directory / name).symlink_to(tool)


def make_app(directory, scheme, version="2.3.4", build="202601020304", revision="ab123cd"):
    """Write a minimal app bundle like the Release build of scheme."""
    import plistlib
    app = Path(directory) / f"MacDesktop {scheme}.app"
    resources = app / "Contents/Frameworks/WebRTC.framework/Versions/A/Resources"
    resources.mkdir(parents=True)
    (resources / "PrivacyInfo.xcprivacy").touch()
    executable = app / f"Contents/MacOS/MacDesktop {scheme}"
    executable.parent.mkdir(parents=True)
    executable.write_text("app")
    executable.chmod(0o755)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        "MacDesktopSourceRevision": revision,
        "CFBundleDisplayName": f"MacDesktop {scheme}",
        "CFBundleIdentifier": f"com.dkeepersun.macdesktop.{scheme.lower()}",
        "CFBundleExecutable": f"MacDesktop {scheme}",
        "LSMinimumSystemVersion": "15.0",
    }))
    return app


SOURCE = r"""
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys

tool = Path(sys.argv[0]).name
args = sys.argv[1:]
root = Path(os.environ["TEST_ROOT"])
env = os.environ.get
team = "TESTTEAM01"

with open(root / "calls.jsonl", "a") as calls:
    calls.write(json.dumps([tool, *args], ensure_ascii=False) + "\n")


def option(flag):
    return args[args.index(flag) + 1]


def tree(directory):
    directory = Path(directory)
    return sorted(str(path.relative_to(directory)) for path in directory.rglob("*"))


if tool == "git":
    assert args[-3:] == ["rev-parse", "--short", "HEAD"], args
    print("ab123cd")
elif tool == "date":
    assert args == ["-u", "+%Y%m%d%H%M"], args
    print("202601020304")
elif tool == "xcodebuild":
    if "-showBuildSettings" in args:
        print(f"    DEVELOPMENT_TEAM = {team}")
        sys.exit()
    assert option("-configuration") == "Release", args
    scheme = option("-scheme")
    settings = dict(item.split("=", 1) for item in args if "=" in item and not item.startswith("-"))
    sys.path.insert(0, os.environ["TEST_TOOLS"])
    from release_test_tools import make_app
    products = Path(option("-derivedDataPath")) / "Build/Products/Release"
    version = env("TEST_CONTROLLER_VERSION", "2.3.4") if scheme == "Controller" else "2.3.4"
    make_app(products, scheme, version, settings["CURRENT_PROJECT_VERSION"],
             settings["MAC_DESKTOP_SOURCE_REVISION"])
elif tool == "security":
    assert args == ["find-identity", "-v", "-p", "basic"], args
    print('  1) 1111 "Apple Development: Test (PERSONAL01)"')
    identities = env("TEST_IDENTITIES", "application,installer").split(",")
    if "application" in identities:
        print(f'  2) 2222 "Developer ID Application: Test ({team})"')
    if "installer" in identities:
        print(f'  3) 3333 "Developer ID Installer: Test ({team})"')
    print(f'  4) 4444 "Developer ID Installer: Someone Else (OTHERTEAM1)"')
elif tool == "codesign":
    if args[0] == "--display":
        path = args[-1]
        framework = path.endswith(".framework")
        flags = "0x0(none)" if env("TEST_NO_RUNTIME") and not framework else "0x10000(runtime)"
        authority = env("TEST_AUTHORITY", f"Developer ID Application: Test ({team})")
        signer = env("TEST_FRAMEWORK_TEAM", team) if framework else team
        print(f"Executable={path}\nCodeDirectory v=20500 size=1 flags={flags} hashes=1+0 location=embedded\n"
              f"Authority={authority}\nTeamIdentifier={signer}", file=sys.stderr)
    elif args[0] == "--verify":
        assert args[:3] == ["--verify", "--deep", "--strict"], args
        attributes = subprocess.run(["xattr", "-r", args[-1]], capture_output=True, text=True).stdout
        if "com.apple.FinderInfo" in attributes:
            print(f"{args[-1]}: resource fork, Finder information, or similar detritus not allowed",
                  file=sys.stderr)
            sys.exit(1)
    elif args[0] == "--force":
        # scripts/prepare-embedded-sparkle.sh. Like the real codesign, a certificate is found only through
        # the keychain search list of the home it runs with; another home lists just the System keychain.
        identity = option("--sign")
        import pwd
        login_home = pwd.getpwuid(os.getuid()).pw_dir
        if identity != "-" and (env("HOME") != login_home or env("CFFIXED_USER_HOME", login_home) != login_home):
            print(f"{identity}: no identity found", file=sys.stderr)
            sys.exit(1)
    else:
        assert args[0] == "--sign" and "--timestamp" in args, args
elif tool == "go":
    assert args[0] == "build", args
    result = Path(option("-o"))
    result.write_text(f"Go service {env('GOOS')}/{env('GOARCH')} {option('-ldflags')}\n")
    result.chmod(0o755)
elif tool == "stat":
    mounted = Path(args[-1]).name == "mount" and (root / "mounted-volume").exists()
    print(2 if mounted else 1)
elif tool == "hdiutil":
    if args[0] == "makehybrid":
        source = Path(args[-1])
        app = next(source.glob("*.app"))
        assert Path(option("-hfs-openfolder")) == source, args
        volume = root / f"{app.stem}-volume"
        shutil.copytree(source, volume, symlinks=True)
        resources = volume / app.name / "Contents/Frameworks/WebRTC.framework/Versions/A/Resources"
        subprocess.run(["xattr", "-wx", "com.apple.FinderInfo", "5445585474747874" + "00" * 24,
                        resources / "PrivacyInfo.xcprivacy"], check=True)
        Path(option("-o")).write_text(str(volume))
    elif args[0] == "attach":
        volume = Path(Path(args[-1]).read_text())
        mount = Path(option("-mountpoint"))
        mount.rmdir()
        volume.rename(mount)
        (root / "mounted-volume").write_text(str(volume))
        if env("TEST_INTERRUPT_ATTACH"):
            os.kill(os.getppid(), signal.SIGTERM)
    elif args[0] == "detach":
        mount = Path(args[-1])
        path = root / "mounted-volume"
        mount.rename(path.read_text())
        mount.mkdir()
        path.unlink()
    else:
        assert args[0] == "convert" and option("-format") == "UDZO", args
        shutil.copy(args[1], option("-o"))
elif tool == "pkgbuild":
    if args[0] == "--analyze":
        payload = Path(option("--root"))
        app = next(payload.glob("*.app"))
        Path(args[-1]).write_bytes(plistlib.dumps([{
            "BundleHasStrictIdentifier": True, "BundleIsRelocatable": True,
            "BundleIsVersionChecked": True, "BundleOverwriteAction": "upgrade",
            "RootRelativeBundlePath": app.name,
        }]))
    else:
        payload = Path(option("--root"))
        scripts = Path(option("--scripts"))
        Path(args[-1]).write_text(json.dumps({
            "identifier": option("--identifier"),
            "version": option("--version"),
            "install-location": option("--install-location"),
            "components": plistlib.loads(Path(option("--component-plist")).read_bytes()),
            "payload": tree(payload),
            "scripts": {path.name: {"text": path.read_text(), "mode": oct(path.stat().st_mode & 0o777)}
                        for path in scripts.iterdir()},
        }, ensure_ascii=False))
elif tool == "productbuild":
    assert "--sign" not in args, args
    resources = Path(option("--resources"))
    packages = Path(option("--package-path"))
    Path(args[-1]).write_text(json.dumps({
        "distribution": Path(option("--distribution")).read_text(),
        "resources": {path.name: path.read_text() for path in resources.iterdir()},
        "packages": {path.name: json.loads(path.read_text()) for path in packages.glob("*.pkg")},
        "signed-by": None,
        "stapled": False,
    }, ensure_ascii=False))
elif tool == "productsign":
    assert args[0] == "--sign" and args[2] == "--timestamp", args
    product = json.loads(Path(args[-2]).read_text())
    product["signed-by"] = args[1]
    Path(args[-1]).write_text(json.dumps(product, ensure_ascii=False))
elif tool == "xcrun":
    if args[0] == "lipo":
        assert args == ["lipo", "-create", *args[2:4], "-output", args[-1]], args
        Path(args[-1]).write_text(Path(args[2]).read_text() + Path(args[3]).read_text())
    elif args[:2] == ["notarytool", "history"]:
        sys.exit(1 if env("TEST_PROFILE_MISSING") else 0)
    elif args[:2] == ["notarytool", "submit"]:
        print(json.dumps({"id": "submission-1", "status": env("TEST_NOTARY_STATUS", "Accepted")}))
    elif args[:2] == ["notarytool", "log"]:
        print(f"notary log for {args[2]}")
    elif args[:2] == ["stapler", "staple"]:
        target = Path(args[-1])
        if target.suffix == ".pkg":
            product = json.loads(target.read_text())
            product["stapled"] = True
            target.write_text(json.dumps(product, ensure_ascii=False))
    else:
        assert args[:2] == ["stapler", "validate"], args
elif tool == "spctl":
    if env("TEST_SPCTL_REJECT"):
        print(f"{args[-1]}: rejected", file=sys.stderr)
        sys.exit(3)
    print(f"{args[-1]}: accepted\nsource=Notarized Developer ID", file=sys.stderr)
"""
