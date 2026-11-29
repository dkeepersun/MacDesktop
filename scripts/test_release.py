"""Exercise the release command without Xcode or a signing certificate."""

import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="release test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / "scripts").mkdir()
        for name in ("release.sh", "dmg_layout.py", "dmg-background.png",
                     "install-macos-server.sh", "uninstall-macos-server.sh"):
            source = REPO / "scripts" / name
            if source.exists():
                shutil.copy(source, self.root / "scripts" / name)
        (self.root / "server").mkdir()
        commands = self.root / "bin"
        commands.mkdir()
        tool = commands / "tool"
        tool.write_text(f"#!{sys.executable}\n" + TOOLS)
        tool.chmod(0o755)
        for name in ("xcodebuild", "git", "date", "codesign", "go", "hdiutil", "stat", "xcrun"):
            (commands / name).symlink_to(tool)
        self.env = {**os.environ, "PATH": f"{commands}:{os.environ['PATH']}",
                    "CODEX_SANDBOX": "", "TEST_ROOT": str(self.root)}

    def release(self, *args, **env):
        return subprocess.run(
            ["bash", self.root / "scripts/release.sh", *args],
            env={**self.env, **env}, capture_output=True, text=True, timeout=60,
        )

    def test_release_packages_the_two_app_versions_and_go_service(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        release = self.root / "dist/releases/2.3.4"
        self.assertEqual(sorted(item.name for item in release.iterdir()), [
            "Controller-2.3.4.dmg", "Host-2.3.4.dmg", "SHA256SUMS",
            "install-macos-server.sh", "mac-desktop-server", "uninstall-macos-server.sh",
        ])
        subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=release, check=True,
                       capture_output=True, text=True)
        self.assertTrue(os.access(release / "mac-desktop-server", os.X_OK))
        for app in ("Host", "Controller"):
            volume = self.root / f"MacDesktop {app}-volume"
            info = plistlib.loads((volume / f"MacDesktop {app}.app/Contents/Info.plist").read_bytes())
            self.assertEqual(info["CFBundleShortVersionString"], "2.3.4")
            self.assertEqual(info["CFBundleVersion"], "202601020304")
            self.assertEqual(info["MacDesktopSourceRevision"], "ab123cd")
            self.assertEqual(os.readlink(volume / "Applications"), "/Applications")
            self.assertTrue((volume / ".background/background.png").is_file())
            self.assertIn(f"MacDesktop {app}.app".encode("utf-16be"), (volume / ".DS_Store").read_bytes())

    def test_ci_uses_adhoc_signing_and_a_separate_output_directory(self):
        output = self.root / "ci-output"
        result = self.release("--ci", output, TEST_CI="1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((output / "2.3.4/Controller-2.3.4.dmg").is_file())
        self.assertFalse((self.root / "dist").exists())

    def test_a_version_mismatch_publishes_no_artifacts(self):
        result = self.release(TEST_CONTROLLER_VERSION="2.3.5")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("2.3.5", result.stderr)
        self.assertFalse((self.root / "dist/releases/2.3.4").exists())

    def test_existing_version_is_preserved(self):
        release = self.root / "dist/releases/2.3.4"
        release.mkdir(parents=True)
        (release / "Host-2.3.4.dmg").write_text("existing")
        result = self.release()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((release / "Host-2.3.4.dmg").read_text(), "existing")

    def test_sandbox_refuses_builds_before_running_tools(self):
        result = self.release(CODEX_SANDBOX="seatbelt")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sandbox", result.stderr)

    def test_images_exclude_finder_metadata_added_to_app_resources(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for app in ("Host", "Controller"):
            bundle = self.root / f"MacDesktop {app}-volume/MacDesktop {app}.app/Contents"
            resource = bundle / "Frameworks/WebRTC.framework/Versions/A/Resources/PrivacyInfo.xcprivacy"
            attributes = subprocess.check_output(["xattr", resource], text=True)
            self.assertNotIn("com.apple.FinderInfo", attributes.splitlines())

    def test_interrupt_after_attach_detaches_the_image(self):
        result = self.release(TEST_INTERRUPT_ATTACH="1")
        self.assertEqual(result.returncode, 143, result.stdout + result.stderr)
        self.assertTrue((self.root / "MacDesktop Host-volume/MacDesktop Host.app").is_dir())
        self.assertFalse((self.root / "mounted-volume").exists())
        self.assertEqual(list((self.root / "dist/releases").iterdir()), [])


TOOLS = r"""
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

def option(flag):
    return args[args.index(flag) + 1]

if tool == "git":
    assert args[-3:] == ["rev-parse", "--short", "HEAD"], args
    print("ab123cd")
elif tool == "date":
    assert args == ["-u", "+%Y%m%d%H%M"], args
    print("202601020304")
elif tool == "xcodebuild":
    assert option("-configuration") == "Release", args
    scheme = option("-scheme")
    if "TEST_CI" in os.environ:
        assert "CODE_SIGN_IDENTITY=-" in args, args
        assert not any(item.startswith(("PRODUCT_BUNDLE_IDENTIFIER=", "ENABLE_HARDENED_RUNTIME=",
                                        "SWIFT_ACTIVE_COMPILATION_CONDITIONS=")) for item in args), args
    else:
        assert not any(item.startswith(("CODE_SIGN_", "DEVELOPMENT_TEAM=", "ENABLE_HARDENED_RUNTIME="))
                       for item in args), args
    app = Path(option("-derivedDataPath")) / f"Build/Products/Release/MacDesktop {scheme}.app/Contents"
    app.mkdir(parents=True)
    resources = app / "Frameworks/WebRTC.framework/Versions/A/Resources"
    resources.mkdir(parents=True)
    (resources / "PrivacyInfo.xcprivacy").touch()
    version = os.getenv("TEST_CONTROLLER_VERSION", "2.3.4") if scheme == "Controller" else "2.3.4"
    settings = dict(item.split("=", 1) for item in args if "=" in item)
    (app / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleShortVersionString": version,
        "CFBundleVersion": settings["CURRENT_PROJECT_VERSION"],
        "MacDesktopSourceRevision": settings["MAC_DESKTOP_SOURCE_REVISION"],
        "CFBundleDisplayName": f"MacDesktop {scheme}",
    }))
elif tool == "codesign":
    assert args[:3] == ["--verify", "--deep", "--strict"], args
elif tool == "go":
    result = Path(option("-o"))
    result.write_text("Go service")
    result.chmod(0o755)
elif tool == "xcrun":
    assert args == ["lipo", "-create", *args[2:4], "-output", args[-1]], args
    shutil.copy2(args[2], args[-1])
elif tool == "stat":
    mounted = Path(args[-1]).name == "mount" and (root / "mounted-volume").exists()
    print(2 if mounted else 1)
elif tool == "hdiutil":
    if args[0] == "makehybrid":
        source = Path(args[-1])
        app = next(source.glob("*.app"))
        assert option("-hfs-openfolder") == str(source), args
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
        if "TEST_INTERRUPT_ATTACH" in os.environ:
            os.kill(os.getppid(), signal.SIGTERM)
    elif args[0] == "detach":
        mount = Path(args[-1])
        path = root / "mounted-volume"
        mount.rename(path.read_text())
        mount.mkdir()
        path.unlink()
    else:
        assert args[0] == "convert", args
        shutil.copy(args[1], option("-o"))
"""


if __name__ == "__main__":
    unittest.main()
