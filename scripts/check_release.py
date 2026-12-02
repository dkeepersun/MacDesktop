"""Verify the release artifacts that scripts/release.sh --ci built on the CI Mac, with the real tools."""

from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

from check_app_bundle import check_app_bundle

PLATFORMS = ("macos-universal", "linux-amd64", "linux-arm64")


@contextmanager
def mounted(dmg, mount):
    subprocess.run(
        ["hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount, dmg],
        check=True, timeout=60,
    )
    try:
        yield
    finally:
        detach = ["hdiutil", "detach", mount]
        if subprocess.run(detach, timeout=30).returncode:
            subprocess.run([*detach, "-force"], check=True, timeout=30)


def code_directory_hash(app):
    """Verify the app's signature and return its CDHash."""
    subprocess.run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", app], check=True, timeout=30)
    details = subprocess.run(["codesign", "--display", "--verbose=4", app], check=True, timeout=30,
                             capture_output=True, text=True).stderr
    return re.search(r"^CDHash=(\w+)$", details, re.MULTILINE).group(1)


def check_dmg(work, dmg, name, version, revision):
    mount = work / "mount"
    mount.mkdir(exist_ok=True)
    with mounted(dmg, mount):
        app = mount / f"MacDesktop {name}.app"
        if (mount / "Applications").readlink() != Path("/Applications"):
            raise ValueError(f"{dmg.name}: Applications must link to /Applications")
        for path in (mount / ".DS_Store", mount / ".background/background.png"):
            if not path.is_file() or path.stat().st_size == 0:
                raise ValueError(f"{dmg.name}: missing Finder layout: {path.name}")
        cdhash = code_directory_hash(app)
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        if info["CFBundleShortVersionString"] != version:
            raise ValueError(f"{dmg.name}: expected bundle version {version}")
        if info.get("MacDesktopSourceRevision") != revision:
            raise ValueError(f"{dmg.name}: expected Git revision {revision}")
        check_app_bundle(app, signed=True)
        build = info["CFBundleVersion"]
        if len(build) != 12:
            raise ValueError(f"{dmg.name}: expected a YYYYMMDDHHmm build, got {build!r}")
        datetime.strptime(build, "%Y%m%d%H%M")
        print(f"{dmg.name}: mounted release bundle verified · {version} ({build})", flush=True)
        return build, cdhash


def check_pkg(work, pkg, name, cdhash):
    signature = subprocess.run(["pkgutil", "--check-signature", pkg], capture_output=True, text=True, timeout=30)
    if "Status: no signature" not in signature.stdout:
        raise ValueError(f"{pkg.name}: CI builds an unsigned .pkg:\n{signature.stdout}")
    expanded = work / f"{name}-pkg"
    subprocess.run(["pkgutil", "--expand-full", pkg, expanded], check=True, timeout=120)
    distribution = (expanded / "Distribution").read_text()
    for element in ('<welcome file="welcome.html"', '<license file="LICENSE.txt"', 'enable_localSystem="true"'):
        if element not in distribution:
            raise ValueError(f"{pkg.name}: Distribution lacks {element}")
    if "Controller.app" not in (expanded / "Resources/welcome.html").read_text():
        raise ValueError(f"{pkg.name}: the welcome page must explain removing the old apps")
    [component] = expanded.glob("*.pkg")
    package_info = (component / "PackageInfo").read_text()
    for attribute in ('install-location="/Applications"', 'relocatable="false"'):
        if attribute not in package_info:
            raise ValueError(f"{pkg.name}: PackageInfo lacks {attribute}")
    if "stat -f %Su /dev/console" not in (component / "Scripts/postinstall").read_text():
        raise ValueError(f"{pkg.name}: postinstall must give the app to the console user")
    if "pgrep" not in (component / "Scripts/preinstall").read_text():
        raise ValueError(f"{pkg.name}: preinstall must check whether the app is running")
    if code_directory_hash(component / f"Payload/MacDesktop {name}.app") != cdhash:
        raise ValueError(f"{pkg.name}: the app differs from the one in the DMG")
    print(f"{pkg.name}: installs the DMG's app into /Applications, unsigned", flush=True)


def check_update_archive(work, archive, name, version, build, cdhash):
    """The Sparkle update archive holds the DMG's app itself, unpacked the way Sparkle does (ditto)."""
    unpacked = work / f"{name}-zip"
    subprocess.run(["ditto", "-x", "-k", archive, unpacked], check=True, timeout=120)
    if sorted(path.name for path in unpacked.iterdir()) != [f"MacDesktop {name}.app"]:
        raise ValueError(f"{archive.name}: must hold only MacDesktop {name}.app: {list(unpacked.iterdir())}")
    app = unpacked / f"MacDesktop {name}.app"
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if (info["CFBundleShortVersionString"], info["CFBundleVersion"]) != (version, build):
        raise ValueError(f"{archive.name}: expected {version} ({build})")
    if code_directory_hash(app) != cdhash:
        raise ValueError(f"{archive.name}: the app differs from the one in the DMG")
    print(f"{archive.name}: holds the DMG's app", flush=True)


def check_server(work, release, version, build):
    for platform in PLATFORMS:
        name = f"MacDesktop-Server-{version}-{platform}"
        subprocess.run(["tar", "-xzf", release / f"{name}.tar.gz", "-C", work], check=True, timeout=60)
        package = work / name
        binary = package / "bin/mac-desktop-server"
        if (package / "VERSION").read_text() != f"{version} ({build})\n":
            raise ValueError(f"{name}: VERSION must name {version} ({build})")
        if platform == "macos-universal":
            architectures = subprocess.check_output(["xcrun", "lipo", "-archs", binary], text=True).split()
            if set(architectures) != {"arm64", "x86_64"}:
                raise ValueError(f"Go service must support Apple Silicon and Intel: {architectures}")
            printed = subprocess.check_output([binary, "--version"], text=True, timeout=30)
            if printed != f"{version} ({build})\n":
                raise ValueError(f"{name}: --version printed {printed!r}")
            subprocess.run([
                sys.executable, Path(__file__).with_name("test_macos_server_install.py"), "--release", package,
            ], check=True, timeout=90)
        else:
            description = subprocess.check_output(["file", "-b", binary], text=True)
            machine = {"linux-amd64": "x86-64", "linux-arm64": "ARM aarch64"}[platform]
            if not description.startswith("ELF 64-bit LSB") or machine not in description:
                raise ValueError(f"{name}: expected a {machine} ELF binary, got {description}")
        print(f"{name}: verified", flush=True)


if __name__ == "__main__":
    work = Path(sys.argv[1]).resolve()
    (release,) = work.iterdir()
    version = release.name
    revision = subprocess.check_output(["git", "rev-parse", "--short", "HEAD"], text=True).strip()
    # The update archives carry the build number; CI has no EdDSA key, so there are no appcasts.
    host_archives = sorted(release.glob(f"MacDesktop-Host-{version}-*.zip"))
    if len(host_archives) != 1:
        raise ValueError(f"expected one MacDesktop-Host-{version}-<build>.zip, found {host_archives}")
    archive_build = host_archives[0].stem.removeprefix(f"MacDesktop-Host-{version}-")
    expected = sorted([*(f"MacDesktop-{app}-{version}.{kind}" for app in ("Host", "Controller") for kind in ("dmg", "pkg")),
                       *(f"MacDesktop-{app}-{version}-{archive_build}.zip" for app in ("Host", "Controller")),
                       *(f"MacDesktop-Server-{version}-{platform}.tar.gz" for platform in PLATFORMS), "SHA256SUMS"])
    if sorted(path.name for path in release.iterdir()) != expected:
        raise ValueError(f"release files differ from {expected}: {sorted(path.name for path in release.iterdir())}")
    subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=release, check=True)
    if len((release / "SHA256SUMS").read_text().splitlines()) != len(expected) - 1:
        raise ValueError("SHA256SUMS must list every other release file")
    builds = set()
    with tempfile.TemporaryDirectory(dir=work) as scratch:
        scratch = Path(scratch)
        for app in ("Host", "Controller"):
            build, cdhash = check_dmg(scratch, release / f"MacDesktop-{app}-{version}.dmg", app, version, revision)
            check_pkg(scratch, release / f"MacDesktop-{app}-{version}.pkg", app, cdhash)
            if archive_build != build:
                raise ValueError(f"update archives are named for build {archive_build}, the apps are {build}")
            check_update_archive(scratch, release / f"MacDesktop-{app}-{version}-{archive_build}.zip", app,
                                 version, build, cdhash)
            builds.add(build)
        if len(builds) != 1:
            raise ValueError(f"DMG build numbers differ: {sorted(builds)}")
        check_server(scratch, release, version, builds.pop())
