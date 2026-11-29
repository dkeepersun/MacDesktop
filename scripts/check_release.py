"""Verify mounted macOS release artifacts and the Go service installer on the CI Mac."""

from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
import plistlib
import subprocess
import sys

from check_app_bundle import check_app_bundle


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


def check_dmg(work, dmg, name, version, revision):
    mount = work / "mount"
    mount.mkdir(exist_ok=True)
    with mounted(dmg, mount):
        app = mount / f"{name}.app"
        if (mount / "Applications").readlink() != Path("/Applications"):
            raise ValueError(f"{dmg.name}: Applications must link to /Applications")
        for path in (mount / ".DS_Store", mount / ".background/background.png"):
            if not path.is_file() or path.stat().st_size == 0:
                raise ValueError(f"{dmg.name}: missing Finder layout: {path.name}")
        subprocess.run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", app],
                       check=True, timeout=30)
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        if info["CFBundleShortVersionString"] != version:
            raise ValueError(f"{dmg.name}: expected bundle version {version}")
        if info.get("MacDesktopSourceRevision") != revision:
            raise ValueError(f"{dmg.name}: expected Git revision {revision}")
        if info["CFBundleIdentifier"] != f"com.dkeepersun.macdesktop.{name.lower()}":
            raise ValueError(f"{dmg.name}: unexpected bundle identifier {info['CFBundleIdentifier']}")

        check_app_bundle(app)
        build = info["CFBundleVersion"]
        if len(build) != 12:
            raise ValueError(f"{dmg.name}: expected a YYYYMMDDHHmm build, got {build!r}")
        datetime.strptime(build, "%Y%m%d%H%M")
        print(f"{dmg.name}: mounted release bundle verified · {version} ({build})", flush=True)
        return build


def check_service(release):
    source = release / "mac-desktop-server"
    architectures = subprocess.check_output(["xcrun", "lipo", "-archs", source], text=True).split()
    if set(architectures) != {"arm64", "x86_64"}:
        raise ValueError(f"Go service must support Apple Silicon and Intel: {architectures}")
    subprocess.run([
        sys.executable, Path(__file__).with_name("test_macos_server_install.py"), "--release", release,
    ], check=True, timeout=90)
    print("Go service: verified packaged installer, upgrade, and uninstall with simulated launchctl",
          flush=True)


if __name__ == "__main__":
    work = Path(sys.argv[1]).resolve()
    (release,) = work.iterdir()
    version = release.name
    revision = subprocess.check_output(["git", "rev-parse", "--short", "HEAD"], text=True).strip()
    subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=release, check=True)
    builds = {check_dmg(work, release / f"{app}-{version}.dmg", app, version, revision)
              for app in ("Host", "Controller")}
    if len(builds) != 1:
        raise ValueError(f"DMG build numbers differ: {sorted(builds)}")
    check_service(release)
