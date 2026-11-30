"""Exercise scripts/package.sh without a signing certificate, Apple's notary service or Installer.

package.sh turns one built app into MacDesktop-<app>-<version>.dmg and .pkg. The disk image,
installer and notarization tools are fakes from release_test_tools; the .pkg scripts run for real
against fake stat, pgrep and chown.
"""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

import release_test_tools as tools

REPO = Path(__file__).resolve().parents[1]
DEVELOPER_ID = ["--developer-id", tools.APPLICATION, tools.INSTALLER]


class PackageTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="package test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for path in ("scripts/package.sh", "scripts/dmg_layout.py", "packaging/dmg", "packaging/pkg", "LICENSE"):
            source = REPO / path
            target = self.root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            if source.is_dir():
                shutil.copytree(source, target)
            else:
                shutil.copy2(source, target)
        tools.install(self.root / "bin", sys.executable)
        self.output = self.root / "output"
        self.output.mkdir()
        self.environment = {
            key: value for key, value in os.environ.items() if key not in ("CODEX_SANDBOX", "NOTARY_PROFILE")
        }
        self.environment.update(PATH=f"{self.root / 'bin'}:{os.environ['PATH']}", TEST_ROOT=str(self.root),
                                TEST_TOOLS=str(Path(__file__).parent))

    def package(self, scheme="Host", *options, **environment):
        app = self.root / "build" / f"MacDesktop {scheme}.app"
        if not app.exists():
            tools.make_app(app.parent, scheme)
        return subprocess.run(
            ["bash", self.root / "scripts/package.sh", *options, app, self.output],
            env={**self.environment, **environment}, capture_output=True, text=True, timeout=60,
        )

    def calls(self, tool=None, first=None):
        log = self.root / "calls.jsonl"
        calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        return [call for call in calls
                if (tool is None or call[0] == tool) and (first is None or call[1] == first)]

    def product(self, name):
        return json.loads((self.output / name).read_text())

    def test_unsigned_package_writes_a_dmg_and_an_installer_for_the_app(self):
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(path.name for path in self.output.iterdir()),
                         ["MacDesktop-Host-2.3.4.dmg", "MacDesktop-Host-2.3.4.pkg"])
        self.assertIsNone(self.product("MacDesktop-Host-2.3.4.pkg")["signed-by"])
        for tool in ("productsign", "spctl"):
            self.assertEqual(self.calls(tool), [], tool)
        self.assertEqual(self.calls("codesign", "--sign"), [])
        self.assertEqual(self.calls("xcrun"), [])

    def test_dmg_has_the_app_an_applications_link_and_the_apps_own_background(self):
        for scheme in ("Host", "Controller"):
            with self.subTest(scheme=scheme):
                result = self.package(scheme)
                self.assertEqual(result.returncode, 0, result.stderr)
                volume = Path((self.output / f"MacDesktop-{scheme}-2.3.4.dmg").read_text())
                self.assertEqual(volume, self.root / f"MacDesktop {scheme}-volume")
                self.assertTrue((volume / f"MacDesktop {scheme}.app/Contents/Info.plist").is_file())
                self.assertEqual(os.readlink(volume / "Applications"), "/Applications")
                self.assertEqual((volume / ".background/background.png").read_bytes(),
                                 (REPO / f"packaging/dmg/background-{scheme}.png").read_bytes())
                self.assertIn(f"MacDesktop {scheme}.app".encode("utf-16be"), (volume / ".DS_Store").read_bytes())
                [makehybrid] = self.calls("hdiutil", "makehybrid")
                self.assertEqual(makehybrid[makehybrid.index("-hfs-volume-name") + 1], f"MacDesktop {scheme}")
                (self.root / "calls.jsonl").unlink()

    def test_dmg_excludes_finder_metadata_that_breaks_the_strict_signature(self):
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        resource = (self.root / "MacDesktop Host-volume/MacDesktop Host.app/Contents/Frameworks/"
                    "WebRTC.framework/Versions/A/Resources/PrivacyInfo.xcprivacy")
        attributes = subprocess.check_output(["xattr", resource], text=True)
        self.assertNotIn("com.apple.FinderInfo", attributes.splitlines())

    def test_installer_puts_the_same_app_in_applications_without_relocating_it(self):
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        product = self.product("MacDesktop-Host-2.3.4.pkg")
        [(name, component)] = product["packages"].items()
        self.assertEqual(component["install-location"], "/Applications")
        self.assertEqual(component["identifier"], "com.dkeepersun.macdesktop.host.pkg")
        self.assertEqual(component["version"], "2.3.4")
        [bundle] = component["components"]
        self.assertEqual(bundle["RootRelativeBundlePath"], "MacDesktop Host.app")
        # A relocatable bundle would be "upgraded" wherever another copy lives, such as a mounted DMG.
        self.assertIs(bundle["BundleIsRelocatable"], False)
        volume = self.root / "MacDesktop Host-volume"
        self.assertEqual(component["payload"],
                         sorted(str(path.relative_to(volume)) for path in volume.rglob("*")
                                if path.is_relative_to(volume / "MacDesktop Host.app")))
        self.assertEqual(sorted(component["scripts"]), ["postinstall", "preinstall"])
        for script in component["scripts"].values():
            self.assertEqual(script["mode"], "0o755")
            self.assertIn("MacDesktop Host", script["text"])
            self.assertNotIn("@APP_NAME@", script["text"])

        distribution = product["distribution"]
        self.assertIn(f'<pkg-ref id="com.dkeepersun.macdesktop.host.pkg" version="2.3.4" '
                      f'onConclusion="none">{name}</pkg-ref>', distribution)
        self.assertIn('<welcome file="welcome.html" mime-type="text/html"/>', distribution)
        self.assertIn('<license file="LICENSE.txt" mime-type="text/plain"/>', distribution)
        self.assertIn('<domains enable_anywhere="false" enable_currentUserHome="false" '
                      'enable_localSystem="true"/>', distribution)
        self.assertIn('<os-version min="15.0"/>', distribution)
        self.assertIn("<title>MacDesktop Host</title>", distribution)
        self.assertEqual(product["resources"]["LICENSE.txt"], (REPO / "LICENSE").read_text())
        welcome = product["resources"]["welcome.html"]
        self.assertIn("安装 MacDesktop Host", welcome)
        self.assertIn("先把「应用程序」里旧的 Host.app 和 Controller.app 移到废纸篓", welcome)
        self.assertNotIn("@APP_", welcome)
        self.assertIsNone(product["signed-by"])

    def test_developer_id_signs_notarizes_and_staples_both_artifacts(self):
        result = self.package("Controller", *DEVELOPER_ID, NOTARY_PROFILE="team-notary")
        self.assertEqual(result.returncode, 0, result.stderr)
        product = self.product("MacDesktop-Controller-2.3.4.pkg")
        self.assertEqual(product["signed-by"], tools.INSTALLER)
        self.assertIs(product["stapled"], True)

        dmg = str(self.output / "MacDesktop-Controller-2.3.4.dmg")
        steps = [call[:2] for call in self.calls()
                 if any(arg.endswith("MacDesktop-Controller-2.3.4.dmg") for arg in call)]
        self.assertEqual(steps, [["hdiutil", "convert"], ["codesign", "--sign"], ["xcrun", "notarytool"],
                                 ["xcrun", "stapler"], ["xcrun", "stapler"], ["spctl", "--assess"]])
        self.assertIn(["codesign", "--sign", tools.APPLICATION, "--timestamp"],
                      [call[:4] for call in self.calls("codesign", "--sign")])
        submissions = self.calls("xcrun", "notarytool")
        self.assertEqual([Path(call[3]).suffix for call in submissions], [".dmg", ".pkg"])
        for call in submissions:
            self.assertEqual(call[call.index("--keychain-profile") + 1], "team-notary")
        self.assertEqual([call[call.index("--type") + 1] for call in self.calls("spctl")], ["open", "install"])
        self.assertTrue(Path(dmg).is_file())

    def test_developer_id_refuses_an_app_without_a_developer_id_signature(self):
        for environment, message in (
            ({"TEST_AUTHORITY": "Apple Development: Test (PERSONAL01)"},
             "not signed with a Developer ID Application certificate"),
            ({"TEST_NO_RUNTIME": "1"}, "missing the Hardened Runtime"),
            ({"TEST_FRAMEWORK_TEAM": "OTHERTEAM1"}, "WebRTC.framework is not re-signed by team TESTTEAM01"),
        ):
            with self.subTest(message=message):
                result = self.package("Host", *DEVELOPER_ID, **environment)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertEqual(self.calls("hdiutil"), [])
                self.assertEqual(list(self.output.iterdir()), [])

    def test_rejected_notarization_prints_the_log_and_publishes_nothing(self):
        result = self.package("Host", *DEVELOPER_ID, TEST_NOTARY_STATUS="Invalid")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("notary log for submission-1", result.stderr)
        self.assertIn("ended with status Invalid", result.stderr)
        self.assertEqual(list(self.output.iterdir()), [])

    def test_gatekeeper_rejection_publishes_nothing(self):
        result = self.package("Host", *DEVELOPER_ID, TEST_SPCTL_REJECT="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Gatekeeper rejected MacDesktop-Host-2.3.4.dmg", result.stderr)
        self.assertEqual(list(self.output.iterdir()), [])

    def test_existing_artifacts_are_not_overwritten(self):
        (self.output / "MacDesktop-Host-2.3.4.pkg").write_text("shipped")
        result = self.package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("already exists", result.stderr)
        self.assertEqual((self.output / "MacDesktop-Host-2.3.4.pkg").read_text(), "shipped")
        self.assertEqual(self.calls("hdiutil"), [])

    def test_interrupt_after_attach_detaches_the_image(self):
        result = self.package(TEST_INTERRUPT_ATTACH="1")
        self.assertEqual(result.returncode, 143, result.stdout + result.stderr)
        self.assertTrue((self.root / "MacDesktop Host-volume/MacDesktop Host.app").is_dir())
        self.assertFalse((self.root / "mounted-volume").exists())
        self.assertEqual(list(self.output.iterdir()), [])

    def test_dry_run_runs_no_tools(self):
        result = subprocess.run(["bash", self.root / "scripts/package.sh", "--dry-run"], env=self.environment,
                                capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("notarize", result.stdout)
        self.assertEqual(self.calls(), [])

    def test_refuses_to_run_inside_the_codex_sandbox(self):
        result = self.package(CODEX_SANDBOX="seatbelt")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Codex sandbox", result.stderr)
        self.assertEqual(self.calls(), [])


class InstallerScriptTest(unittest.TestCase):
    """Run the .pkg preinstall and postinstall scripts the way Installer does: as root, with $2 set
    to the install location."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="installer scripts ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.applications = self.root / "Applications"
        (self.applications / "MacDesktop Host.app/Contents").mkdir(parents=True)
        commands = self.root / "bin"
        commands.mkdir()
        fake = commands / "fake"
        fake.write_text(f"#!{sys.executable}\n" + INSTALLER_COMMANDS)
        fake.chmod(0o755)
        for name in ("stat", "chown", "pgrep", "id", "launchctl"):
            (commands / name).symlink_to(fake)
        self.environment = {**os.environ, "PATH": f"{commands}:{os.environ['PATH']}", "TEST_ROOT": str(self.root),
                            "USER": "root", "TEST_CONSOLE_USER": "alice"}

    def run_script(self, name, **environment):
        script = self.root / name
        script.write_text((REPO / "packaging/pkg" / name).read_text().replace("@APP_NAME@", "MacDesktop Host"))
        return subprocess.run(
            ["/bin/bash", script, "/tmp/MacDesktop-Host-2.3.4.pkg", self.applications, "/", "/"],
            env={**self.environment, **environment}, capture_output=True, text=True, timeout=10,
        )

    def calls(self):
        log = self.root / "calls.log"
        return log.read_text().splitlines() if log.exists() else []

    def test_postinstall_gives_the_app_to_the_console_user_not_to_root(self):
        result = self.run_script("postinstall")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), ["stat -f %Su /dev/console",
                                        f"chown -R alice {self.applications}/MacDesktop Host.app"])

    def test_postinstall_leaves_the_app_alone_without_a_console_user(self):
        for user in ("root", "loginwindow"):
            with self.subTest(user=user):
                (self.root / "calls.log").unlink(missing_ok=True)
                result = self.run_script("postinstall", TEST_CONSOLE_USER=user)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("chown", "\n".join(self.calls()))

    def test_preinstall_continues_when_the_app_is_not_running(self):
        result = self.run_script("preinstall")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), [f"pgrep -f -- {self.applications}/MacDesktop Host.app/Contents/MacOS/"])

    def test_preinstall_asks_the_user_to_quit_a_running_app_and_stops(self):
        result = self.run_script("preinstall", TEST_RUNNING="1")
        self.assertEqual(result.returncode, 1)
        calls = self.calls()
        self.assertFalse(any(call.split()[0] in ("kill", "pkill", "killall") for call in calls), calls)
        [alert] = [call for call in calls if call.startswith("launchctl")]
        self.assertTrue(alert.startswith("launchctl asuser 501 sudo -u alice osascript "), alert)
        self.assertIn("MacDesktop Host 正在运行", alert)
        self.assertIn("请先退出 MacDesktop Host", alert)


INSTALLER_COMMANDS = r"""
import os
from pathlib import Path
import sys

name = Path(sys.argv[0]).name
args = sys.argv[1:]
env = os.environ.get
with open(Path(env("TEST_ROOT")) / "calls.log", "a") as log:
    print(name, *args, file=log)
if name == "stat":
    assert args == ["-f", "%Su", "/dev/console"], args
    print(env("TEST_CONSOLE_USER"))
elif name == "pgrep":
    sys.exit(0 if env("TEST_RUNNING") else 1)
elif name == "id":
    assert args == ["-u", "alice"], args
    print(501)
"""


if __name__ == "__main__":
    unittest.main()
