"""Exercise the release command without Xcode, a signing certificate or Apple's notary service."""

import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

import release_test_tools as tools

REPO = Path(__file__).resolve().parents[1]
RELEASE_FILES = [
    "MacDesktop-Controller-2.3.4.dmg", "MacDesktop-Controller-2.3.4.pkg",
    "MacDesktop-Host-2.3.4.dmg", "MacDesktop-Host-2.3.4.pkg",
    "MacDesktop-Server-2.3.4-linux-amd64.tar.gz", "MacDesktop-Server-2.3.4-linux-arm64.tar.gz",
    "MacDesktop-Server-2.3.4-macos-universal.tar.gz", "SHA256SUMS",
]


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="release test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for path in ("scripts/release.sh", "scripts/package.sh", "scripts/build-server-package.sh",
                     "scripts/dmg_layout.py", "scripts/install-macos-server.sh",
                     "scripts/uninstall-macos-server.sh", "packaging", "deploy", "LICENSE"):
            source = REPO / path
            target = self.root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            if source.is_dir():
                shutil.copytree(source, target)
            else:
                shutil.copy2(source, target)
        (self.root / "server").mkdir()
        tools.install(self.root / "bin", sys.executable)
        self.env = {key: value for key, value in os.environ.items() if key != "NOTARY_PROFILE"}
        # No Developer ID certificate unless a test adds one.
        self.env.update(PATH=f"{self.root / 'bin'}:{os.environ['PATH']}", CODEX_SANDBOX="",
                        TEST_ROOT=str(self.root), TEST_TOOLS=str(Path(__file__).parent), TEST_IDENTITIES="")

    def release(self, *args, **env):
        return subprocess.run(
            ["bash", self.root / "scripts/release.sh", *args],
            env={**self.env, **env}, capture_output=True, text=True, timeout=120,
        )

    def calls(self, tool=None, first=None):
        log = self.root / "calls.jsonl"
        calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        return [call for call in calls
                if (tool is None or call[0] == tool) and (first is None or call[1] == first)]

    def builds(self):
        return [call for call in self.calls("xcodebuild") if "-showBuildSettings" not in call]

    def test_release_writes_the_apps_installers_server_packages_and_checksums(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        release = self.root / "dist/releases/2.3.4"
        self.assertEqual(sorted(item.name for item in release.iterdir()), RELEASE_FILES)
        checked = subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=release, check=True,
                                 capture_output=True, text=True).stdout.splitlines()
        self.assertEqual(sorted(line.removesuffix(": OK") for line in checked), RELEASE_FILES[:-1])
        self.assertIn("GitHub Release tag: v2.3.4-202601020304", result.stdout)

        for app in ("Host", "Controller"):
            volume = self.root / f"MacDesktop {app}-volume"
            info = plistlib.loads((volume / f"MacDesktop {app}.app/Contents/Info.plist").read_bytes())
            self.assertEqual(info["CFBundleShortVersionString"], "2.3.4")
            self.assertEqual(info["CFBundleVersion"], "202601020304")
            self.assertEqual(info["MacDesktopSourceRevision"], "ab123cd")
            product = json.loads((release / f"MacDesktop-{app}-2.3.4.pkg").read_text())
            [component] = product["packages"].values()
            self.assertEqual(component["install-location"], "/Applications")
            self.assertIn(f"MacDesktop {app}.app/Contents/Info.plist", component["payload"])

    def test_server_packages_carry_the_release_version_and_build(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for platform, binary in (("macos-universal", "Go service darwin/arm64 {flags}\nGo service darwin/amd64 {flags}\n"),
                                 ("linux-amd64", "Go service linux/amd64 {flags}\n"),
                                 ("linux-arm64", "Go service linux/arm64 {flags}\n")):
            with self.subTest(platform=platform):
                top = f"MacDesktop-Server-2.3.4-{platform}"
                with tarfile.open(self.root / f"dist/releases/2.3.4/{top}.tar.gz") as package:
                    self.assertIn(f"{top}/install.sh", package.getnames())
                    flags = "-X main.version=2.3.4 -X main.build=202601020304"
                    self.assertEqual(package.extractfile(f"{top}/bin/mac-desktop-server").read().decode(),
                                     binary.format(flags=flags))
                    self.assertEqual(package.extractfile(f"{top}/VERSION").read().decode(),
                                     "2.3.4 (202601020304)\n")

    def test_without_a_developer_id_installer_certificate_the_installers_are_unsigned(self):
        # A Developer ID Application certificate alone cannot sign a .pkg; another team's does not count.
        result = self.release(TEST_IDENTITIES="application")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        hints = [line for line in result.stdout.splitlines() if "Developer ID Installer" in line]
        self.assertEqual(hints, ["release: no Developer ID Installer certificate for team TESTTEAM01: "
                                 "the .pkg files are not signed and nothing is notarized"])
        for app in ("Host", "Controller"):
            product = json.loads((self.root / f"dist/releases/2.3.4/MacDesktop-{app}-2.3.4.pkg").read_text())
            self.assertIsNone(product["signed-by"])
        for tool in ("productsign", "spctl"):
            self.assertEqual(self.calls(tool), [], tool)
        self.assertEqual(self.calls("xcrun", "notarytool"), [])
        self.assertEqual(self.calls("codesign", "--sign"), [])
        # The apps keep the project's own signing settings.
        for call in self.builds():
            self.assertFalse(any(arg.startswith(("CODE_SIGN_", "DEVELOPMENT_TEAM=", "OTHER_CODE_SIGN_FLAGS="))
                                 for arg in call), call)

    def test_developer_id_signs_the_apps_and_notarizes_every_installer(self):
        result = self.release(TEST_IDENTITIES="application,installer", NOTARY_PROFILE="team-notary")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for call in self.builds():
            self.assertIn("CODE_SIGN_STYLE=Manual", call)
            self.assertIn(f"CODE_SIGN_IDENTITY={tools.APPLICATION}", call)
            self.assertIn("DEVELOPMENT_TEAM=TESTTEAM01", call)
            self.assertIn("OTHER_CODE_SIGN_FLAGS=--timestamp", call)
        for app in ("Host", "Controller"):
            product = json.loads((self.root / f"dist/releases/2.3.4/MacDesktop-{app}-2.3.4.pkg").read_text())
            self.assertEqual(product["signed-by"], tools.INSTALLER)
            self.assertIs(product["stapled"], True)
        submitted = sorted(Path(call[3]).name for call in self.calls("xcrun", "notarytool") if call[2] == "submit")
        self.assertEqual(submitted, RELEASE_FILES[:4])
        # The credentials are checked before anything is built.
        [history] = [index for index, call in enumerate(self.calls()) if call[1:3] == ["notarytool", "history"]]
        self.assertEqual(self.calls()[history], ["xcrun", "notarytool", "history", "--keychain-profile", "team-notary"])
        self.assertLess(history, self.calls().index(self.builds()[0]))
        self.assertNotIn("not signed", result.stdout)

    def test_developer_id_installer_without_application_certificate_stops_before_building(self):
        result = self.release(TEST_IDENTITIES="installer")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('no "Developer ID Application" certificate for team TESTTEAM01', result.stderr)
        self.assertEqual(self.builds(), [])

    def test_developer_id_without_notary_credentials_stops_before_building(self):
        result = self.release(TEST_IDENTITIES="application,installer", TEST_PROFILE_MISSING="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("xcrun notarytool store-credentials mac-desktop-notary --apple-id <Apple ID> "
                      "--team-id TESTTEAM01", result.stderr)
        self.assertEqual(self.builds(), [])

    def test_ci_signs_ad_hoc_skips_the_keychain_and_uses_a_separate_output_directory(self):
        output = self.root / "ci-output"
        result = self.release("--ci", output, TEST_IDENTITIES="application,installer")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(sorted(item.name for item in (output / "2.3.4").iterdir()), RELEASE_FILES)
        self.assertFalse((self.root / "dist").exists())
        self.assertEqual(self.calls("security"), [])
        self.assertEqual(self.calls("xcrun", "notarytool"), [])
        self.assertEqual(self.calls("productsign"), [])
        for call in self.builds():
            self.assertIn("CODE_SIGN_IDENTITY=-", call)
            self.assertFalse(any(arg.startswith(("PRODUCT_BUNDLE_IDENTIFIER=", "ENABLE_HARDENED_RUNTIME=",
                                                 "SWIFT_ACTIVE_COMPILATION_CONDITIONS=")) for arg in call), call)
        self.assertIn("the .pkg files are not signed and nothing is notarized", result.stdout)

    def test_a_version_mismatch_publishes_no_artifacts(self):
        result = self.release(TEST_CONTROLLER_VERSION="2.3.5")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("2.3.5", result.stderr)
        self.assertFalse((self.root / "dist/releases/2.3.4").exists())

    def test_existing_version_is_preserved(self):
        release = self.root / "dist/releases/2.3.4"
        release.mkdir(parents=True)
        (release / "MacDesktop-Host-2.3.4.dmg").write_text("existing")
        result = self.release()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((release / "MacDesktop-Host-2.3.4.dmg").read_text(), "existing")

    def test_sandbox_refuses_builds_before_running_tools(self):
        result = self.release(CODEX_SANDBOX="seatbelt")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sandbox", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_failed_packaging_publishes_nothing(self):
        result = self.release(TEST_INTERRUPT_ATTACH="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list((self.root / "dist/releases").iterdir()), [])
        self.assertFalse((self.root / "mounted-volume").exists())


class PrepareEmbeddedSparkleTest(unittest.TestCase):
    """Run the Sparkle build phase the way xcodebuild runs it for scripts/release.sh, with a fake codesign."""

    APPLE_DEVELOPMENT = "F4001E28DF00A6C36CEC7CDA9BE72B7D018A4D9B"

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="sparkle test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        tools.install(self.root / "bin", sys.executable)
        products = self.root / "Products"
        self.framework = products / "MacDesktop Host.app/Contents/Frameworks/Sparkle.framework"
        version = self.framework / "Versions/B"
        (version / "Updater.app/Contents/MacOS").mkdir(parents=True)
        (version / "XPCServices/Installer.xpc").mkdir(parents=True)
        (version / "Autoupdate").write_text("Autoupdate")
        (self.framework / "Versions/Current").symlink_to("B")
        (self.framework / "XPCServices").symlink_to("Versions/Current/XPCServices")
        # release.sh runs xcodebuild with CFFIXED_USER_HOME, and xcodebuild hands it to build phases as HOME.
        xcode_home = self.root / "xcode-home"
        xcode_home.mkdir()
        self.env = {**os.environ, "PATH": f"{self.root / 'bin'}:{os.environ['PATH']}",
                    "TEST_ROOT": str(self.root), "HOME": str(xcode_home), "CFFIXED_USER_HOME": str(xcode_home),
                    "TARGET_BUILD_DIR": str(products), "FULL_PRODUCT_NAME": "MacDesktop Host.app",
                    "FRAMEWORKS_FOLDER_PATH": "MacDesktop Host.app/Contents/Frameworks",
                    "CODE_SIGNING_ALLOWED": "YES", "OTHER_CODE_SIGN_FLAGS": ""}

    def prepare(self, **env):
        return subprocess.run(["bash", REPO / "scripts/prepare-embedded-sparkle.sh"],
                              env={**self.env, **env}, capture_output=True, text=True, timeout=60)

    def signed(self):
        log = self.root / "calls.jsonl"
        calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        return [call[1:] for call in calls if call[0] == "codesign"]

    def assert_signed(self, identity, timestamp):
        current = f"{self.framework}/Versions/Current"
        sign = ["--force", "--sign", identity, "--options", "runtime", timestamp]
        self.assertEqual(self.signed(), [
            [*sign, f"{current}/Autoupdate"],
            [*sign, f"{current}/Updater.app"],
            [*sign, "--preserve-metadata=identifier,entitlements", current],
        ])
        self.assertFalse((self.framework / "Versions/B/XPCServices").exists())
        self.assertFalse((self.framework / "XPCServices").is_symlink())

    # DKS-539: codesign looked for the keychain identity with the xcodebuild home and found none.
    def test_apple_development_finds_the_identity_while_xcodebuild_has_its_own_home(self):
        result = self.prepare(EXPANDED_CODE_SIGN_IDENTITY=self.APPLE_DEVELOPMENT)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_signed(self.APPLE_DEVELOPMENT, "--timestamp=none")

    def test_developer_id_finds_the_identity_and_keeps_the_secure_timestamp(self):
        result = self.prepare(EXPANDED_CODE_SIGN_IDENTITY=tools.APPLICATION, OTHER_CODE_SIGN_FLAGS="--timestamp")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_signed(tools.APPLICATION, "--timestamp")

    def test_ci_signs_ad_hoc(self):
        result = self.prepare(EXPANDED_CODE_SIGN_IDENTITY="-")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_signed("-", "--timestamp=none")

    def test_unsigned_builds_only_remove_the_xpc_services(self):
        result = self.prepare(CODE_SIGNING_ALLOWED="NO", EXPANDED_CODE_SIGN_IDENTITY="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.signed(), [])
        self.assertFalse((self.framework / "Versions/B/XPCServices").exists())


class ServerPackageTest(unittest.TestCase):
    """Build the three Go service packages with the real Go toolchain."""

    platforms = ("macos-universal", "linux-amd64", "linux-arm64")

    @classmethod
    def setUpClass(cls):
        (REPO / ".build").mkdir(exist_ok=True)
        cls.temporary = tempfile.TemporaryDirectory(prefix="server packages ", dir=REPO / ".build")
        cls.output = Path(cls.temporary.name)
        cls.result = subprocess.run(
            ["bash", REPO / "scripts/build-server-package.sh", "2.3.4", "202601020304", cls.output,
             *cls.platforms],
            capture_output=True, text=True, timeout=600,
        )

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    def setUp(self):
        self.assertEqual(self.result.returncode, 0, self.result.stderr)

    def package(self, platform):
        return self.output / f"MacDesktop-Server-2.3.4-{platform}.tar.gz"

    def unpack(self, platform):
        destination = Path(tempfile.mkdtemp(dir=self.output))
        # Unpack the way a user would; tarfile's extraction filters need a newer Python than CI's.
        subprocess.run(["tar", "-xzf", self.package(platform), "-C", destination], check=True)
        return destination / f"MacDesktop-Server-2.3.4-{platform}"

    def test_prints_one_package_per_platform(self):
        self.assertEqual(self.result.stdout.splitlines(), [str(self.package(p)) for p in self.platforms])

    def test_each_package_is_one_directory_with_the_service_scripts_and_documents(self):
        linux_support = {"env.example", "fetch-dependencies.sh", "publish-certificate.sh",
                         "turnserver.conf.template", "mac-desktop.service", "mac-desktop-turn.service",
                         "mac-desktop-turn.tmpfiles", "mac-desktop-turn-log.service", "mac-desktop-turn-log.timer",
                         "trim-turn-log.sh", "mac-desktop-certificate.service", "mac-desktop-certificate.timer"}
        common = {"bin", "bin/mac-desktop-server", "install.sh", "uninstall.sh", "README.md", "VERSION",
                  "LICENSE"}
        for platform in self.platforms:
            with self.subTest(platform=platform), tarfile.open(self.package(platform)) as archive:
                top = f"MacDesktop-Server-2.3.4-{platform}"
                expected = common | (linux_support if platform.startswith("linux") else set())
                self.assertEqual(set(archive.getnames()), {top, *(f"{top}/{name}" for name in expected)})
                self.assertEqual({(m.uid, m.gid) for m in archive.getmembers()}, {(0, 0)})
                self.assertFalse(any(m.pax_headers for m in archive.getmembers()))
                for name in ("bin/mac-desktop-server", "install.sh", "uninstall.sh"):
                    self.assertEqual(archive.getmember(f"{top}/{name}").mode & 0o777, 0o755, name)
                version = archive.extractfile(f"{top}/VERSION").read().decode()
                self.assertEqual(version, "2.3.4 (202601020304)\n")
                readme = archive.extractfile(f"{top}/README.md").read().decode()
                self.assertIn("--version", readme)
                self.assertIn("uninstall.sh", readme)

    def test_linux_packages_hold_the_deploy_installer_and_a_binary_for_their_architecture(self):
        for platform, machine in (("linux-amd64", b"\x3e\x00"), ("linux-arm64", b"\xb7\x00")):
            with self.subTest(platform=platform):
                package = self.unpack(platform)
                self.assertEqual((package / "install.sh").read_bytes(),
                                 (REPO / "deploy/install.sh").read_bytes())
                header = (package / "bin/mac-desktop-server").read_bytes()[:20]
                # ELF, 64-bit, little-endian, then e_machine: x86-64 or AArch64.
                self.assertEqual(header[:5], b"\x7fELF\x02")
                self.assertEqual(header[18:20], machine)
                readme = (package / "README.md").read_text()
                self.assertIn("TURN 依赖会在安装时从源码编译", readme)

    def test_macos_package_holds_a_universal_binary_that_prints_its_version(self):
        package = self.unpack("macos-universal")
        binary = package / "bin/mac-desktop-server"
        architectures = subprocess.check_output(["xcrun", "lipo", "-archs", binary], text=True).split()
        self.assertEqual(set(architectures), {"arm64", "x86_64"})
        self.assertEqual(subprocess.check_output([binary, "--version"], text=True), "2.3.4 (202601020304)\n")
        self.assertEqual((package / "install.sh").read_bytes(),
                         (REPO / "scripts/install-macos-server.sh").read_bytes())
        result = subprocess.run(
            [sys.executable, REPO / "scripts/test_macos_server_install.py", "--release", package],
            capture_output=True, text=True, timeout=90,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_unknown_platform_writes_nothing(self):
        with tempfile.TemporaryDirectory(dir=self.output) as output:
            result = subprocess.run(
                ["bash", REPO / "scripts/build-server-package.sh", "2.3.4", "1", output, "windows-amd64"],
                capture_output=True, text=True, timeout=60,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("unknown platform windows-amd64", result.stderr)
            self.assertEqual(list(Path(output).iterdir()), [])


if __name__ == "__main__":
    unittest.main()
