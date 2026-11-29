"""Exercise scripts/package.sh without Xcode, a signing certificate or Apple's notary service."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
TOOLS = ("xcodebuild", "security", "xcrun", "codesign", "hdiutil", "spctl")


class PackageTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "scripts").mkdir()
        shutil.copy(REPO / "scripts/package.sh", self.root / "scripts/package.sh")
        commands = self.root / "bin"
        commands.mkdir()
        shim = commands / "shim"
        shim.write_text(f"#!{sys.executable}\n" + COMMANDS)
        shim.chmod(0o755)
        for tool in TOOLS:
            (commands / tool).symlink_to(shim)
        self.environment = {
            key: value for key, value in os.environ.items()
            if key not in ("CODEX_SANDBOX", "NOTARY_PROFILE")
        }
        self.environment.update(PATH=f"{commands}:{os.environ['PATH']}", TEST_ROOT=str(self.root))

    def package(self, *args, **environment):
        return subprocess.run(
            ["bash", str(self.root / "scripts/package.sh"), *args],
            env={**self.environment, **environment}, capture_output=True, text=True, timeout=60,
        )

    def calls(self):
        log = self.root / "calls.jsonl"
        if not log.exists():
            return []
        return [json.loads(line) for line in log.read_text().splitlines()]

    def calls_of(self, tool, first_arg=None):
        return [call for call in self.calls()
                if call[0] == tool and (first_arg is None or call[1] == first_arg)]

    def test_release_notarizes_and_staples_a_dmg_per_app(self):
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)

        out = self.root / "dist/0.1.0"
        self.assertEqual(sorted(path.name for path in out.iterdir()),
                         ["MacDesktop-Controller-0.1.0.dmg", "MacDesktop-Host-0.1.0.dmg", "SHA256SUMS"])
        self.assertEqual(len((out / "SHA256SUMS").read_text().splitlines()), 2)
        self.assertEqual([call[-1] for call in self.calls_of("export-method")],
                         ["developer-id", "developer-id"])

        for scheme in ("Host", "Controller"):
            contents = Path(f"{self.root}/.build/package/dmg/MacDesktop-{scheme}-0.1.0.dmg.contents")
            self.assertTrue((contents / f"MacDesktop {scheme}.app/Contents/Info.plist").is_file())
            self.assertEqual(os.readlink(contents / "Applications"), "/Applications")

            dmg_steps = [call[:2] for call in self.calls()
                         if any(arg.endswith(f"MacDesktop-{scheme}-0.1.0.dmg") for arg in call)]
            self.assertEqual(dmg_steps[:4], [["hdiutil", "create"], ["codesign", "--sign"],
                                             ["xcrun", "notarytool"], ["xcrun", "stapler"]])

        volumes = [call[call.index("-volname") + 1] for call in self.calls_of("hdiutil", "create")]
        self.assertEqual(volumes, ["MacDesktop Host", "MacDesktop Controller"])

    def test_missing_developer_id_certificate_stops_before_archiving(self):
        result = self.package(TEST_IDENTITY="0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('no "Developer ID Application" certificate for team TESTTEAM01', result.stderr)
        self.assertIn("Manage Certificates", result.stderr)
        self.assertEqual(self.calls_of("xcodebuild", "archive"), [])

    def test_missing_notary_credentials_stop_before_archiving(self):
        result = self.package(TEST_PROFILE_MISSING="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("xcrun notarytool store-credentials mac-desktop-notary --apple-id <Apple ID> "
                      "--team-id TESTTEAM01", result.stderr)
        self.assertEqual(self.calls_of("xcodebuild", "archive"), [])

    def test_rejected_notarization_prints_the_log_and_publishes_nothing(self):
        result = self.package(TEST_NOTARY_STATUS="Invalid")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("notary log for submission-1", result.stderr)
        self.assertIn("ended with status Invalid", result.stderr)
        self.assertFalse((self.root / "dist").exists())

    def test_app_without_hardened_runtime_is_not_packaged(self):
        result = self.package(TEST_NO_RUNTIME="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing the Hardened Runtime", result.stderr)
        self.assertEqual(self.calls_of("hdiutil", "create"), [])

    def test_app_signed_without_developer_id_is_not_packaged(self):
        result = self.package(TEST_AUTHORITY="Apple Development: Test (PERSONAL01)")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not signed with a Developer ID Application certificate", result.stderr)
        self.assertEqual(self.calls_of("hdiutil", "create"), [])

    def test_webrtc_framework_signed_by_another_team_is_not_packaged(self):
        result = self.package(TEST_FRAMEWORK_TEAM="OTHERTEAM1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("WebRTC.framework is not re-signed by team TESTTEAM01", result.stderr)

    def test_existing_release_version_is_not_overwritten(self):
        out = self.root / "dist/0.1.0"
        out.mkdir(parents=True)
        (out / "MacDesktop-Host-0.1.0.dmg").write_text("shipped")
        result = self.package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Raise MARKETING_VERSION", result.stderr)
        self.assertEqual((out / "MacDesktop-Host-0.1.0.dmg").read_text(), "shipped")
        self.assertEqual(self.calls_of("xcrun", "notarytool")[1:], [])

    def test_apps_with_different_versions_are_not_packaged(self):
        result = self.package(TEST_CONTROLLER_VERSION="0.2.0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Controller version 0.2.0 differs from Host version 0.1.0", result.stderr)

    def test_gatekeeper_rejection_fails_the_release(self):
        result = self.package(TEST_SPCTL_REJECT="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Gatekeeper rejected MacDesktop-Host-0.1.0.dmg", result.stderr)
        self.assertFalse((self.root / "dist").exists())

    def test_development_build_skips_developer_id_and_notarization(self):
        result = self.package("--development", TEST_IDENTITY="0", TEST_PROFILE_MISSING="1",
                              TEST_AUTHORITY="Apple Development: Test (PERSONAL01)")
        self.assertEqual(result.returncode, 0, result.stderr)
        out = self.root / "dist/0.1.0-dev"
        self.assertEqual(sorted(path.name for path in out.iterdir()),
                         ["MacDesktop-Controller-0.1.0-dev.dmg", "MacDesktop-Host-0.1.0-dev.dmg",
                          "SHA256SUMS"])
        self.assertEqual([call[-1] for call in self.calls_of("export-method")], ["debugging", "debugging"])
        self.assertEqual(self.calls_of("xcrun"), [])
        self.assertEqual(self.calls_of("codesign", "--sign"), [])

    def test_dry_run_runs_no_tools(self):
        result = self.package("--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("notarize", result.stdout)
        self.assertEqual(self.calls(), [])

    def test_refuses_to_sign_inside_the_codex_sandbox(self):
        result = self.package(CODEX_SANDBOX="seatbelt")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Codex sandbox", result.stderr)
        self.assertEqual(self.calls(), [])


COMMANDS = r"""
import json
import os
from pathlib import Path
import plistlib
import shutil
import sys

tool = Path(sys.argv[0]).name
args = sys.argv[1:]
root = Path(os.environ["TEST_ROOT"])
env = os.environ.get
team = "TESTTEAM01"


def log(*call):
    with open(root / "calls.jsonl", "a") as calls:
        calls.write(json.dumps(list(call), ensure_ascii=False) + "\n")


def value(flag):
    return args[args.index(flag) + 1]


log(tool, *args)

if tool == "xcodebuild":
    if "-showBuildSettings" in args:
        print(f"    DEVELOPMENT_TEAM = {team}")
    elif "archive" in args:
        scheme = value("-scheme")
        app = Path(value("-archivePath")) / f"Products/Applications/MacDesktop {scheme}.app"
        (app / "Contents/Frameworks/WebRTC.framework").mkdir(parents=True)
        version = env("TEST_CONTROLLER_VERSION", "0.1.0") if scheme == "Controller" else "0.1.0"
        info = {"CFBundleShortVersionString": version, "CFBundleVersion": "7",
                "CFBundleDisplayName": f"MacDesktop {scheme}"}
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    elif "-exportArchive" in args:
        options = plistlib.loads(Path(value("-exportOptionsPlist")).read_bytes())
        log("export-method", options["method"])
        applications = Path(value("-archivePath")) / "Products/Applications"
        for app in applications.iterdir():
            shutil.copytree(app, Path(value("-exportPath")) / app.name, symlinks=True)
elif tool == "security":
    print('  1) 1111 "Apple Development: Test (PERSONAL01)"')
    if env("TEST_IDENTITY", "1") == "1":
        print(f'  2) 2222 "Developer ID Application: Test ({team})"')
    print("     2 valid identities found")
elif tool == "codesign":
    if args[0] == "--display":
        path = args[-1]
        framework = path.endswith(".framework")
        flags = "0x0(none)" if env("TEST_NO_RUNTIME") == "1" and not framework else "0x10000(runtime)"
        signer = env("TEST_FRAMEWORK_TEAM", team) if framework else team
        authority = env("TEST_AUTHORITY", f"Developer ID Application: Test ({team})")
        print(f"Executable={path}\nCodeDirectory v=20500 size=1 flags={flags} hashes=1+0 location=embedded\n"
              f"Authority={authority}\nTeamIdentifier={signer}", file=sys.stderr)
elif tool == "xcrun":
    if args[:2] == ["notarytool", "history"]:
        sys.exit(1 if env("TEST_PROFILE_MISSING") == "1" else 0)
    elif args[:2] == ["notarytool", "submit"]:
        print(json.dumps({"id": "submission-1", "status": env("TEST_NOTARY_STATUS", "Accepted")}))
    elif args[:2] == ["notarytool", "log"]:
        print(f"notary log for {args[2]}")
elif tool == "hdiutil":
    if args[0] == "create":
        dmg = Path(args[-1])
        shutil.copytree(value("-srcfolder"), f"{dmg}.contents", symlinks=True)
        dmg.write_text("dmg")
    elif args[0] == "attach":
        print(f"/dev/disk9\tGUID_partition_scheme\t\n/dev/disk9s1\tApple_HFS\t{args[-1]}.contents")
elif tool == "spctl":
    if env("TEST_SPCTL_REJECT") == "1":
        print(f"{args[-1]}: rejected", file=sys.stderr)
        sys.exit(3)
    print(f"{args[-1]}: accepted\nsource=Notarized Developer ID", file=sys.stderr)
"""


if __name__ == "__main__":
    unittest.main()
