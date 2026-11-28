"""Verify mounted macOS release artifacts and the Go service lifecycle on the CI Mac."""

from contextlib import contextmanager
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import time
from urllib.request import urlopen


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


def wait_for_log(path, pattern, process=None, offset=0):
    for _ in range(80):
        if path.exists():
            with path.open("rb") as file:
                file.seek(offset)
                text = file.read().decode(errors="replace")
            if match := re.search(pattern, text):
                return match
        if process is not None and process.poll() is not None:
            break
        time.sleep(0.25)
    raise RuntimeError(f"{path.name}: expected {pattern!r}; output:\n"
                       f"{path.read_text(errors='replace') if path.exists() else '(empty)'}")


def check_dmg(work, dmg, name, version, build, ready):
    mount = work / "mount"
    mount.mkdir(exist_ok=True)
    home = work / "app-home"
    home.mkdir(exist_ok=True)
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
        if (info["CFBundleShortVersionString"], info["CFBundleVersion"]) != (version, build):
            raise ValueError(f"{dmg.name}: bundle version/build {info['CFBundleShortVersionString']}/"
                             f"{info['CFBundleVersion']} differs from expected {version}/{build}")

        log = work / f"{name}.log"
        env = {**os.environ, "HOME": str(home), "CFFIXED_USER_HOME": str(home)}
        with log.open("wb") as output, subprocess.Popen(
            [app / "Contents/MacOS" / info["CFBundleExecutable"]],
            env=env, stdout=output, stderr=subprocess.STDOUT,
        ) as process:
            try:
                wait_for_log(log, ready, process)
                if process.poll() is not None:
                    raise RuntimeError(f"{name} quit during launch")
                print(f"{dmg.name}: {ready} · {version} ({build})", flush=True)
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()


def check_service(work, release):
    source = release / "mac-desktop-server"
    architectures = subprocess.check_output(["xcrun", "lipo", "-archs", source], text=True).split()
    if set(architectures) != {"arm64", "x86_64"}:
        raise ValueError(f"Go service must support Apple Silicon and Intel: {architectures}")
    home = work / "service-home"
    agents = home / "Library/LaunchAgents"
    agents.mkdir(parents=True)
    label = f"com.dkeepersun.macdesktop.server.release-check.{os.getpid()}"
    job = f"gui/{os.getuid()}/{label}"
    plist = agents / f"{label}.plist"
    log = home / "Library/Logs/mac-desktop-server.log"
    binary = home / "Library/Application Support/mac-desktop-server/mac-desktop-server"
    env = {**os.environ, "HOME": str(home)}
    tools = work / "service-scripts"
    tools.mkdir()
    install = tools / "install-macos-server.sh"
    uninstall = tools / "uninstall-macos-server.sh"

    # Use the shipped scripts with a different label for this CI invocation.
    # The runner's login session may already be running the owner's service.
    old_label = "label=com.dkeepersun.macdesktop.server\n"
    script = (release / install.name).read_text()
    if script.count(old_label) != 1:
        raise ValueError("cannot isolate the LaunchAgent label")
    install.write_text(script.replace(old_label, f"label={label}\n"))
    install.chmod(0o755)
    shutil.copy2(release / uninstall.name, uninstall)
    # Exercise adoption of a plist from an older installation and bind to an
    # unoccupied loopback port so the runner's other services are unaffected.
    plist.write_bytes(plistlib.dumps({
        "Label": label,
        "ProgramArguments": [str(source), "-listen", "127.0.0.1:0"],
    }))
    try:
        previous_pid = None
        for _ in range(2):
            log_size = log.stat().st_size if log.exists() else 0
            subprocess.run([install, source], check=True, env=env, timeout=30)
            state = subprocess.check_output(["launchctl", "print", job], text=True, timeout=10)
            pid = re.search(r"^\s*pid = (\d+)\s*$", state, re.MULTILINE)
            if not pid or not re.search(r"^\s*state = running\s*$", state, re.MULTILINE):
                raise ValueError(f"{job} is not running")
            if previous_pid == pid[1] or binary.read_bytes() != source.read_bytes():
                raise ValueError("upgrade did not replace the executable and restart the Go service")
            previous_pid = pid[1]
            port = wait_for_log(log, r"signaling listening on http://127\.0\.0\.1:(\d+)", offset=log_size)[1]
            with urlopen(f"http://127.0.0.1:{port}/", timeout=5) as response:
                if response.status != 200:
                    raise ValueError(f"unexpected Go service response: {response.status}")
        saved_log = log.read_bytes()
        subprocess.run([uninstall], check=True, env=env, timeout=30)
        if subprocess.run(["launchctl", "print", job], capture_output=True, timeout=10).returncode == 0:
            raise ValueError(f"{job} remains loaded after uninstall")
        if binary.exists() or plist.exists() or log.read_bytes() != saved_log:
            raise ValueError("uninstall must remove the executable and plist and keep the log")
        print("Go service: installed, restarted in place, and uninstalled with log retained", flush=True)
    finally:
        if subprocess.run(["launchctl", "print", job], capture_output=True, timeout=10).returncode == 0:
            subprocess.run(["launchctl", "bootout", job], check=True, timeout=15)


if __name__ == "__main__":
    work = Path(sys.argv[1]).resolve()
    (release,) = work.iterdir()
    version = release.name
    build = subprocess.check_output(["git", "rev-list", "--count", "HEAD"], text=True).strip()
    subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=release, check=True)
    for app, ready in (("Host", "主机菜单栏就绪"), ("Controller", "控制端主窗口就绪")):
        check_dmg(work, release / f"{app}-{version}.dmg", app, version, build, ready)
    check_service(work, release)
