"""Fake Xcode, signing, notarization, disk image, installer, Sparkle and GitHub tools for the release tests.

Every call is appended to calls.jsonl in TEST_ROOT. The fakes write inspectable artifacts:
- a component or product .pkg is a JSON description of what pkgbuild/productbuild received;
- a disk image names the directory that holds the volume's files (TEST_ROOT/<app>-volume);
- gh release create writes what it would upload to TEST_ROOT/github-release.json.
Sparkle's generate_keys keeps its "login keychain" in TEST_ROOT/keychain.json (see add_key), never in a real
keychain, and the fake keys are not EdDSA keys. Like the real tools, generate_keys, generate_appcast and
sign_update use the keychain account given with --account, or Sparkle's shared default "ed25519" without it.
generate_keys -x records the umask it ran with in TEST_ROOT/export-umask.
Environment switches:
  TEST_IDENTITIES      "application,installer" (default), "application", "installer" or "" (none)
  TEST_PROFILE_MISSING notarytool history fails
  TEST_NOTARY_STATUS   status that notarytool submit reports (default Accepted)
  TEST_SPCTL_REJECT    spctl rejects everything
  TEST_AUTHORITY       signing authority that codesign --display reports
  TEST_NO_RUNTIME      the app lacks the Hardened Runtime
  TEST_GET_TASK_ALLOW  comma-separated names of the code (such as "MacDesktop Host.app") that codesign reports
                       with com.apple.security.get-task-allow
  TEST_FRAMEWORK_TEAM  team that signed the embedded WebRTC.framework
  TEST_BUILD_SETTINGS_STDERR  text that xcodebuild -showBuildSettings writes to stderr
  TEST_BUILD_SETTINGS_EXIT    exit status of xcodebuild -showBuildSettings (default 0)
  TEST_CONTROLLER_VERSION  version of the Controller app that xcodebuild builds
  TEST_INTERRUPT_ATTACH    hdiutil attach sends SIGTERM to its parent
  TEST_SPARKLE_DOWNLOAD_FAIL  the fake scripts/sparkle_tools.py (SPARKLE_TOOLS) cannot download Sparkle
  TEST_NEW_PRIVATE_KEY     private key that generate_keys creates (default "new test key")
  TEST_KEYCHAIN_DENIED     the login keychain refuses generate_keys access, as when it is locked or the user
                           clicked "Deny" (Sparkle 2.10.1's message for errSecAuthFailed)
  TEST_APPCAST_SWAP        generate_appcast swaps sparkle:version and sparkle:shortVersionString
  TEST_APPCAST_UNSIGNED    generate_appcast leaves out the archive's signature
  TEST_SIGNATURE_BAD       sign_update --verify rejects everything
  TEST_GIT_STATUS          what git status --porcelain prints (default nothing: a clean worktree)
  TEST_PREVIOUS_TAG        the release tag git describe finds (default v2.3.3-202512010000, "" for none)
  TEST_GH_LOGGED_OUT       gh auth status fails
  TEST_COMMIT_NOT_PUSHED   GitHub does not know HEAD
  TEST_TAG_EXISTS          the release tag already exists on GitHub
  TEST_UPLOAD_FAIL         gh release create fails while uploading
  TEST_EXTRA_ARTIFACT      generate_appcast also leaves MacDesktop-Extra.txt next to the appcast
"""

import base64
import hashlib
import json
from pathlib import Path

NAMES = ("xcodebuild", "security", "git", "date", "codesign", "go", "hdiutil", "stat", "xcrun",
         "pkgbuild", "productbuild", "productsign", "spctl", "gh")
TEAM = "TESTTEAM01"
APPLICATION = f"Developer ID Application: Test ({TEAM})"
INSTALLER = f"Developer ID Installer: Test ({TEAM})"
COMMIT = "ab123cd" + "0" * 33
ACCOUNT = "com.dkeepersun.macdesktop"  # the project's keychain account for the EdDSA key
PREVIOUS_TAG = "v2.3.3-202512010000"
COMMIT_TITLES = ["DKS-1 第一条改动 (#1)", "DKS-2 第二条改动 (#2)"]

# Stands in for scripts/sparkle_tools.py: the "unpacked" Sparkle tools are links to the fake tool.
SPARKLE_TOOLS = """import json, os, sys
from pathlib import Path
root = Path(os.environ["TEST_ROOT"])
with open(root / "calls.jsonl", "a") as calls:
    calls.write(json.dumps(["sparkle_tools.py", *sys.argv[1:]]) + "\\n")
if os.environ.get("TEST_SPARKLE_DOWNLOAD_FAIL"):
    print("Could not download Sparkle-2.10.1-for-Swift-Package-Manager.zip after 4 attempts", file=sys.stderr)
    sys.exit(1)
directory = Path(sys.argv[1])
directory.mkdir(parents=True)
for name in ("generate_keys", "generate_appcast", "sign_update"):
    (directory / name).symlink_to(root / "bin/release-test-tool")
"""


def install(directory, python):
    """Put the fake tools first on a PATH made of directory."""
    directory.mkdir(parents=True, exist_ok=True)
    tool = directory / "release-test-tool"
    tool.write_text(f"#!{python}\n" + SOURCE)
    tool.chmod(0o755)
    for name in NAMES:
        (directory / name).symlink_to(tool)


def public_key(private):
    """The fake public key of a fake private key: 32 bytes in base64, shaped like Sparkle's."""
    return base64.b64encode(hashlib.sha256(private.encode()).digest()).decode()


def add_key(root, private="release test key", account=ACCOUNT):
    """Put a private key under `account` into the fake login keychain under root and return its public key."""
    path = Path(root) / "keychain.json"
    items = json.loads(path.read_text()) if path.exists() else {}
    path.write_text(json.dumps({**items, account: private}))
    return public_key(private)


def keychain_items(root):
    """The fake login keychain: {account: private key}."""
    path = Path(root) / "keychain.json"
    return json.loads(path.read_text()) if path.exists() else {}


def make_app(directory, scheme, version="2.3.4", build="202601020304", revision="ab123cd", public_ed_key=""):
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
        "SUPublicEDKey": public_ed_key,
        "SURequireSignedFeed": True,
    }))
    return app


SOURCE = r"""
import base64
import hashlib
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


account = "ed25519"  # Sparkle's default keychain account
if tool in ("generate_keys", "generate_appcast", "sign_update") and args[:1] == ["--account"]:
    account, args = args[1], args[2:]


def keychain():
    path = root / "keychain.json"
    items = json.loads(path.read_text()) if path.exists() else {}
    return {"private": items[account]} if account in items else None


def store(private):
    path = root / "keychain.json"
    items = json.loads(path.read_text()) if path.exists() else {}
    path.write_text(json.dumps({**items, account: private}))


def public_key(private):
    return base64.b64encode(hashlib.sha256(private.encode()).digest()).decode()


def signature(private, data):
    return base64.b64encode(hashlib.sha512(private.encode() + data).digest()).decode()


if tool == "git":
    assert args[0] == "-C" and Path(args[1]).resolve() == root.resolve(), args
    command = args[2:]
    previous = env("TEST_PREVIOUS_TAG", "v2.3.3-202512010000")
    if command == ["rev-parse", "--short", "HEAD"]:
        print("ab123cd")
    elif command == ["rev-parse", "HEAD"]:
        print("ab123cd" + "0" * 33)
    elif command == ["status", "--porcelain"]:
        print(env("TEST_GIT_STATUS", ""), end="")
    elif command == ["fetch", "--quiet", "--tags", "origin"]:
        pass
    elif command == ["describe", "--tags", "--abbrev=0", "--match", "v[0-9]*", "HEAD"]:
        if not previous:
            print("fatal: No names found, cannot describe anything.", file=sys.stderr)
            sys.exit(128)
        print(previous)
    else:
        assert command == ["log", "--no-merges", "--format=- %s", f"{previous}..HEAD"], args
        print("- DKS-1 第一条改动 (#1)\n- DKS-2 第二条改动 (#2)")
elif tool == "date":
    assert args == ["-u", "+%Y%m%d%H%M"], args
    print("202601020304")
elif tool == "xcodebuild":
    # Like Xcode: SPARKLE_PUBLIC_ED_KEY comes from macOS/Config/Updates.xcconfig, where "//" starts a comment
    # and "$()" (an empty setting) expands to nothing.
    xcconfig = root / "macOS/Config/Updates.xcconfig"
    lines = xcconfig.read_text().splitlines() if xcconfig.exists() else []
    key = next((line.split("//", 1)[0].split("=", 1)[1].replace("$()", "").strip()
                for line in lines if line.split("//", 1)[0].split("=", 1)[0].strip() == "SPARKLE_PUBLIC_ED_KEY"), "")
    if "-showBuildSettings" in args:
        print(env("TEST_BUILD_SETTINGS_STDERR", ""), end="", file=sys.stderr)
        status = int(env("TEST_BUILD_SETTINGS_EXIT", "0"))
        if status:
            sys.exit(status)
        print(f"    DEVELOPMENT_TEAM = {team}\n    MARKETING_VERSION = 2.3.4\n    SPARKLE_PUBLIC_ED_KEY = {key}")
        sys.exit()
    assert option("-configuration") == "Release", args
    scheme = option("-scheme")
    settings = dict(item.split("=", 1) for item in args if "=" in item and not item.startswith("-"))
    sys.path.insert(0, os.environ["TEST_TOOLS"])
    from release_test_tools import make_app
    products = Path(option("-derivedDataPath")) / "Build/Products/Release"
    version = env("TEST_CONTROLLER_VERSION", "2.3.4") if scheme == "Controller" else "2.3.4"
    # Like the real build: SUPublicEDKey is SPARKLE_PUBLIC_ED_KEY.
    make_app(products, scheme, version, settings["CURRENT_PROJECT_VERSION"],
             settings["MAC_DESKTOP_SOURCE_REVISION"], key)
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
    if args[0] == "--display" and "--entitlements" in args:
        assert args[1:4] == ["--entitlements", "-", "--xml"], args
        path = args[-1]
        print(f"Executable={path}", file=sys.stderr)
        if Path(path).name in env("TEST_GET_TASK_ALLOW", "").split(","):
            sys.stdout.buffer.write(plistlib.dumps({"com.apple.security.get-task-allow": True}))
    elif args[0] == "--display":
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
elif tool == "generate_keys":
    # Like Sparkle 2.10.1, which prints its errors to standard output.
    if env("TEST_KEYCHAIN_DENIED", ""):
        print("ERROR: Access denied. Can't check existing keys in the keychain.\n"
              "Go to Keychain Access.app, lock the login keychain, then unlock it again.")
        sys.exit(1)
    key = keychain()
    if args == ["-p"]:
        if not key:
            print("ERROR: No existing signing key found!")
            sys.exit(1)
        print(public_key(key["private"]))
    elif args == []:
        if not key:
            key = {"private": env("TEST_NEW_PRIVATE_KEY", "new test key")}
            store(key["private"])
        print(f"<key>SUPublicEDKey</key>\n<string>{public_key(key['private'])}</string>")
    elif args[0] == "-x":
        assert len(args) == 2, args
        if not key:
            sys.exit(1)
        umask = os.umask(0)
        os.umask(umask)
        (root / "export-umask").write_text(oct(umask))
        # Like a tool that creates the file with the default mode: the umask decides who can read it.
        Path(args[1]).write_text(key["private"])
    else:
        assert args[0] == "-f" and len(args) == 2, args
        if key:
            print("ERROR! There is already a key in your keychain", file=sys.stderr)
            sys.exit(1)
        store(Path(args[1]).read_text())
elif tool == "generate_appcast":
    import zipfile
    key = keychain()
    if not key:
        print("Unable to find the private EdDSA key in your keychain", file=sys.stderr)
        sys.exit(1)
    assert option("--maximum-deltas") == "0" and "--embed-release-notes" in args, args
    [archive] = Path(args[-1]).glob("*.zip")
    notes = archive.with_suffix(".md")
    notes = notes.read_text() if notes.exists() else ""
    with zipfile.ZipFile(archive) as contents:
        [plist] = [name for name in contents.namelist()
                   if name.endswith(".app/Contents/Info.plist") and not name.startswith("__MACOSX")]
        info = plistlib.loads(contents.read(plist))
    build, version = info["CFBundleVersion"], info["CFBundleShortVersionString"]
    if env("TEST_APPCAST_SWAP"):
        build, version = version, build
    # Like the real tool: an app whose SUPublicEDKey is not this key's gets no signature, and no error.
    signed = info["SUPublicEDKey"] == public_key(key["private"]) and not env("TEST_APPCAST_UNSIGNED")
    archive_signature = f' sparkle:edSignature="{signature(key["private"], archive.read_bytes())}"' if signed else ""
    body = (
        '<?xml version="1.0" standalone="yes"?><!-- sparkle-sign-warning:\nsigned by Sparkle\n-->'
        '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"><channel>'
        f'<title>{info["CFBundleDisplayName"]}</title><item><title>{version}</title>'
        f'<sparkle:version>{build}</sparkle:version>'
        f'<sparkle:shortVersionString>{version}</sparkle:shortVersionString>'
        f'<description sparkle:format="markdown"><![CDATA[{notes}]]></description>'
        f'<enclosure url="{option("--download-url-prefix")}{archive.name}" length="{archive.stat().st_size}"'
        f' type="application/octet-stream"{archive_signature}></enclosure></item></channel></rss>'
    )
    Path(option("-o")).write_text(
        f"{body}<!-- sparkle-signatures:\nedSignature: {signature(key['private'], body.encode())}\n"
        f"length: {len(body.encode())}\n-->\n"
    )
    if env("TEST_EXTRA_ARTIFACT"):
        (Path(option("-o")).parent / "MacDesktop-Extra.txt").write_text("not in the upload list")
elif tool == "sign_update":
    assert args[0] == "--verify", args
    key = keychain()
    target = Path(args[1])
    if target.suffix == ".xml":
        body, _, trailer = target.read_text().partition("<!-- sparkle-signatures:")
        valid = trailer.split()[1] == signature(key["private"], body.encode())
    else:
        valid = args[2] == signature(key["private"], target.read_bytes())
    if env("TEST_SIGNATURE_BAD") or not valid:
        print(f"Error: the signature of {target.name} is not valid", file=sys.stderr)
        sys.exit(1)
elif tool == "gh":
    repository = "repos/dkeepersun/MacDesktop/"
    if args[:2] == ["auth", "status"]:
        sys.exit(1 if env("TEST_GH_LOGGED_OUT") else 0)
    elif args[0] == "api":
        assert args[1].startswith(repository) and args[2:] == ["--silent"], args
        if args[1].startswith(repository + "commits/") and env("TEST_COMMIT_NOT_PUSHED"):
            print("gh: No commit found for SHA (HTTP 422)", file=sys.stderr)
            sys.exit(1)
        if args[1].startswith(repository + "git/ref/tags/") and not env("TEST_TAG_EXISTS"):
            print("gh: Not Found (HTTP 404)", file=sys.stderr)
            sys.exit(1)
    elif args[:2] == ["release", "create"]:
        uploads = args[args.index("--") + 1:]
        for name in uploads:
            assert Path(name).is_file(), name
        (root / "github-release.json").write_text(json.dumps({
            "notes": Path(option("--notes-file")).read_text(), "uploads": uploads,
        }, ensure_ascii=False))
        if env("TEST_UPLOAD_FAIL"):
            print("HTTP 502: upload failed", file=sys.stderr)
            sys.exit(1)
    else:
        assert args[:2] == ["release", "edit"], args
elif tool == "spctl":
    if env("TEST_SPCTL_REJECT"):
        print(f"{args[-1]}: rejected", file=sys.stderr)
        sys.exit(3)
    print(f"{args[-1]}: accepted\nsource=Notarized Developer ID", file=sys.stderr)
"""
