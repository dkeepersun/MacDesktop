"""Exercise the release command without Xcode, a signing certificate, Apple's notary service, Sparkle's tools,
an EdDSA key or GitHub."""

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
import xml.etree.ElementTree as ElementTree
import zipfile

import check_appcast
import release_test_tools as tools

REPO = Path(__file__).resolve().parents[1]
BUILD = "202601020304"
TAG = f"v2.3.4-{BUILD}"
DOWNLOADS = f"https://github.com/dkeepersun/MacDesktop/releases/download/{TAG}/"
ZIPS = [f"MacDesktop-Controller-2.3.4-{BUILD}.zip", f"MacDesktop-Host-2.3.4-{BUILD}.zip"]
APPCASTS = ["appcast-controller.xml", "appcast-host.xml"]
RELEASE_FILES = sorted([
    "MacDesktop-Controller-2.3.4.dmg", "MacDesktop-Controller-2.3.4.pkg",
    "MacDesktop-Host-2.3.4.dmg", "MacDesktop-Host-2.3.4.pkg",
    "MacDesktop-Server-2.3.4-linux-amd64.tar.gz", "MacDesktop-Server-2.3.4-linux-arm64.tar.gz",
    "MacDesktop-Server-2.3.4-macos-universal.tar.gz", "SHA256SUMS", *ZIPS,
])
PUBLISHED_FILES = sorted([*RELEASE_FILES, *APPCASTS])
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="release test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for path in ("scripts/release.sh", "scripts/package.sh", "scripts/build-server-package.sh",
                     "scripts/dmg_layout.py", "scripts/install-macos-server.sh", "scripts/check_appcast.py",
                     "scripts/check_app_bundle.py",
                     "scripts/uninstall-macos-server.sh", "macOS/Config/Updates.xcconfig",
                     "packaging", "deploy", "LICENSE"):
            source = REPO / path
            target = self.root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            if source.is_dir():
                shutil.copytree(source, target)
            else:
                shutil.copy2(source, target)
        (self.root / "server").mkdir()
        tools.install(self.root / "bin", sys.executable)
        (self.root / "scripts/sparkle_tools.py").write_text(tools.SPARKLE_TOOLS)
        self.env = {key: value for key, value in os.environ.items() if key != "NOTARY_PROFILE"}
        # No Developer ID certificate and no EdDSA key unless a test adds one.
        self.env.update(PATH=f"{self.root / 'bin'}:{os.environ['PATH']}", CODEX_SANDBOX="",
                        TEST_ROOT=str(self.root), TEST_TOOLS=str(Path(__file__).parent), TEST_IDENTITIES="")

    def add_key(self, configured=True):
        """Put an EdDSA key into the fake login keychain and, unless told not to, its public key into the
        copy of Updates.xcconfig, as scripts/setup-update-signing.sh does."""
        key = tools.add_key(self.root)
        if configured:
            (self.root / "macOS/Config/Updates.xcconfig").write_text(f"SPARKLE_PUBLIC_ED_KEY = {key}\n")
        return key

    def release_directory(self):
        return self.root / "dist/releases/2.3.4"

    def published(self):
        path = self.root / "github-release.json"
        return json.loads(path.read_text()) if path.exists() else None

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

    def test_build_settings_failure_reports_xcode_error_and_stops_before_building(self):
        error = ("xcodebuild: error: Could not resolve package dependencies:\n"
                 "    The repository could not be reached.\n")
        result = self.release(TEST_BUILD_SETTINGS_STDERR=error, TEST_BUILD_SETTINGS_EXIT="74")
        self.assertEqual(result.returncode, 74)
        self.assertEqual(result.stdout, "")
        self.assertTrue(result.stderr.startswith(error), result.stderr)
        self.assertIn("读不了 Xcode 构建设置，没有构建任何东西", result.stderr)
        self.assertEqual(self.builds(), [])

    def test_release_writes_the_apps_installers_server_packages_and_checksums(self):
        warning = "xcodebuild: warning: Using the first of multiple matching destinations."
        result = self.release(TEST_BUILD_SETTINGS_STDERR=f"{warning}\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(warning, result.stdout)
        self.assertNotIn(warning, result.stderr)
        release = self.root / "dist/releases/2.3.4"
        self.assertEqual(sorted(item.name for item in release.iterdir()), RELEASE_FILES)
        checked = subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=release, check=True,
                                 capture_output=True, text=True).stdout.splitlines()
        self.assertEqual(sorted(line.removesuffix(": OK") for line in checked),
                         [name for name in RELEASE_FILES if name != "SHA256SUMS"])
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
        self.assertEqual(submitted, [name for name in RELEASE_FILES if name.endswith((".dmg", ".pkg"))])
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
        # No EdDSA key, no Sparkle download and no GitHub in CI (scripts/verify.sh --release-ci).
        self.assertEqual(self.calls("sparkle_tools.py"), [])
        self.assertEqual(self.calls("gh"), [])
        self.assertIn("--ci 不读钥匙串里的 EdDSA 私钥，不生成 appcast", result.stdout)
        self.assertEqual(self.calls("xcrun", "notarytool"), [])
        self.assertEqual(self.calls("productsign"), [])
        for call in self.builds():
            self.assertIn("CODE_SIGN_IDENTITY=-", call)
            self.assertFalse(any(arg.startswith(("PRODUCT_BUNDLE_IDENTIFIER=", "ENABLE_HARDENED_RUNTIME=",
                                                 "SWIFT_ACTIVE_COMPILATION_CONDITIONS=")) for arg in call), call)
        self.assertIn("the .pkg files are not signed and nothing is notarized", result.stdout)

    def test_an_app_whose_code_allows_debugging_is_not_packaged(self):
        # Both signing paths (DKS-646): the project's development signing and the ad hoc signing of --ci.
        for args in ((), ("--ci", self.root / "ci-output")):
            with self.subTest(args=args):
                (self.root / "calls.jsonl").unlink(missing_ok=True)
                result = self.release(*args, TEST_GET_TASK_ALLOW="MacDesktop Host.app")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("com.apple.security.get-task-allow", result.stderr)
                self.assertIn("MacDesktop Host.app 里有允许调试器附加的代码", result.stderr)
                self.assertEqual(self.calls("hdiutil"), [])
                self.assertFalse((self.root / "dist/releases/2.3.4").exists())
                self.assertFalse((self.root / "ci-output/2.3.4").exists())

    def test_every_built_app_is_checked_for_debugging_entitlements(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        checked = {Path(call[-1]).name for call in self.calls("codesign", "--display") if "--entitlements" in call}
        self.assertEqual(checked, {"MacDesktop Host.app", "MacDesktop Controller.app"})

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

    # Sparkle update archives and appcasts (DKS-502).

    def test_update_archives_hold_the_same_app_as_the_installers(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for app in ("Host", "Controller"):
            archive = self.release_directory() / f"MacDesktop-{app}-2.3.4-{BUILD}.zip"
            with zipfile.ZipFile(archive) as contents:
                names = [name for name in contents.namelist() if not name.startswith("__MACOSX")]
                # ditto --keepParent: the archive holds the app itself, which Sparkle swaps in.
                self.assertTrue(all(name.startswith(f"MacDesktop {app}.app/") for name in names), names)
                info = plistlib.loads(contents.read(f"MacDesktop {app}.app/Contents/Info.plist"))
            self.assertEqual((info["CFBundleShortVersionString"], info["CFBundleVersion"]), ("2.3.4", BUILD))

    def test_without_a_private_key_the_release_skips_the_appcasts_without_failing(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(sorted(item.name for item in self.release_directory().iterdir()), RELEASE_FILES)
        self.assertIn(f"登录钥匙串里没有 EdDSA 私钥（账户 {tools.ACCOUNT}），跳过 appcast", result.stdout)
        self.assertIn("scripts/setup-update-signing.sh", result.stdout)
        self.assertEqual(self.calls("generate_appcast"), [])
        self.assertEqual(self.calls("gh"), [])

    def test_a_keychain_that_refuses_access_stops_the_release_instead_of_reporting_no_key(self):
        # DKS-680: a locked keychain or a "Deny" click is not a missing key. Without --publish the release
        # would silently leave out the appcasts; with it, dk would be told to create or import a key he has.
        self.add_key()
        for publish in ([], ["--publish"]):
            with self.subTest(publish=publish):
                shutil.rmtree(self.root / "dist", ignore_errors=True)
                result = self.release(*publish, TEST_KEYCHAIN_DENIED="1")
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"读不了登录钥匙串里本项目（账户 {tools.ACCOUNT}）的 Sparkle EdDSA 私钥", result.stderr)
                self.assertIn("Access denied. Can't check existing keys in the keychain.", result.stderr)
                self.assertIn("始终允许", result.stderr)
                self.assertNotIn("钥匙串里没有", result.stdout + result.stderr)
                self.assertEqual(self.builds(), [])
                self.assertEqual(self.calls("gh"), [])

    def test_another_project_s_key_in_sparkle_s_default_account_is_not_used(self):
        # Sparkle's default account "ed25519" is shared by every Sparkle project on the Mac.
        tools.add_key(self.root, "another project's key", account="ed25519")
        (self.root / "macOS/Config/Updates.xcconfig").write_text(
            f"SPARKLE_PUBLIC_ED_KEY = {tools.public_key('another project' + chr(39) + 's key')}\n")
        result = self.release("--publish")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"登录钥匙串里没有本项目（账户 {tools.ACCOUNT}）的 Sparkle EdDSA 私钥", result.stderr)
        self.assertEqual(self.builds(), [])

    def test_with_the_private_key_the_release_writes_signed_appcasts_for_this_release(self):
        self.add_key()
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        release = self.release_directory()
        self.assertEqual(sorted(item.name for item in release.iterdir()), PUBLISHED_FILES)
        checked = subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=release, check=True,
                                 capture_output=True, text=True).stdout.splitlines()
        self.assertEqual(len(checked), len(PUBLISHED_FILES) - 1)
        for app in ("host", "controller"):
            with self.subTest(app=app):
                text = (release / f"appcast-{app}.xml").read_text()
                [item] = ElementTree.fromstring(text).findall("./channel/item")
                self.assertEqual(item.findtext(f"{SPARKLE}version"), BUILD)
                self.assertEqual(item.findtext(f"{SPARKLE}shortVersionString"), "2.3.4")
                archive = f"MacDesktop-{app.capitalize()}-2.3.4-{BUILD}.zip"
                self.assertEqual(item.find("enclosure").get("url"), DOWNLOADS + archive)
                self.assertTrue(item.find("enclosure").get(f"{SPARKLE}edSignature"))
                self.assertIn("<!-- sparkle-signatures:", text)
                # Without --publish the notes come from the local tags.
                self.assertIn(f"{tools.PREVIOUS_TAG} 以来的变更", item.findtext("description"))
                self.assertIn(tools.COMMIT_TITLES[1], item.findtext("description"))
        for call in self.calls("generate_appcast"):
            self.assertEqual(call[1:8], ["--account", tools.ACCOUNT, "--maximum-deltas", "0",
                                         "--embed-release-notes", "--download-url-prefix", DOWNLOADS])
        # Every Sparkle tool uses the project's keychain account, never Sparkle's shared default.
        for call in [*self.calls("generate_keys"), *self.calls("sign_update")]:
            self.assertEqual(call[1:3], ["--account", tools.ACCOUNT], call)
        verified = sorted(Path(call[4]).name for call in self.calls("sign_update"))
        self.assertEqual(verified, sorted([*ZIPS, *APPCASTS]))
        self.assertEqual(self.calls("git", "fetch"), [])
        self.assertEqual(self.calls("gh"), [])

    def test_a_key_that_does_not_match_the_configured_public_key_stops_before_building(self):
        for configured in ("", "SPARKLE_PUBLIC_ED_KEY = " + tools.public_key("some other key") + "\n"):
            with self.subTest(configured=configured):
                self.add_key(configured=False)
                (self.root / "macOS/Config/Updates.xcconfig").write_text(configured or "SPARKLE_PUBLIC_ED_KEY =\n")
                result = self.release()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("SPARKLE_PUBLIC_ED_KEY", result.stderr)
                self.assertIn("不配对", result.stderr)
                self.assertIn("scripts/setup-update-signing.sh", result.stderr)
                self.assertEqual(self.builds(), [])

    def test_the_key_check_reads_the_public_key_the_way_xcode_builds_it_into_the_apps(self):
        # Xcode reads "//" in an xcconfig as the start of a comment; scripts/setup-update-signing.sh writes a
        # key's "//" as "/$()/" (DKS-505). The fake key "key 3947" has a public key with "///" in it.
        key = tools.add_key(self.root, "key 3947")
        self.assertIn("///", key)
        xcconfig = self.root / "macOS/Config/Updates.xcconfig"
        xcconfig.write_text(f"SPARKLE_PUBLIC_ED_KEY = {key.replace('///', '/$()/$()/')}\n")
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(sorted(item.name for item in self.release_directory().iterdir()), PUBLISHED_FILES)
        with zipfile.ZipFile(self.release_directory() / ZIPS[1]) as archive:
            info = plistlib.loads(archive.read("MacDesktop Host.app/Contents/Info.plist"))
        self.assertEqual(info["SUPublicEDKey"], key)

        # Written bare, the apps would get the key cut short: the release stops before building.
        shutil.rmtree(self.root / "dist")
        (self.root / "calls.jsonl").unlink()
        xcconfig.write_text(f"SPARKLE_PUBLIC_ED_KEY = {key}\n")
        result = self.release()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"SPARKLE_PUBLIC_ED_KEY（{key.split('//')[0]}）", result.stderr)
        self.assertIn("不配对", result.stderr)
        self.assertEqual(self.builds(), [])

    def test_an_appcast_with_swapped_versions_is_not_released(self):
        self.add_key()
        result = self.release(TEST_APPCAST_SWAP="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("版本应为", result.stderr)
        self.assertFalse(self.release_directory().exists())

    def test_an_appcast_whose_archive_is_unsigned_is_not_released(self):
        self.add_key()
        result = self.release(TEST_APPCAST_UNSIGNED="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("更新包没有 EdDSA 签名", result.stderr)
        self.assertFalse(self.release_directory().exists())

    def test_a_signature_sparkle_rejects_is_not_released(self):
        self.add_key()
        result = self.release(TEST_SIGNATURE_BAD="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("签名验证不通过", result.stderr)
        self.assertFalse(self.release_directory().exists())

    def test_without_sparkle_tools_nothing_is_built(self):
        result = self.release(TEST_SPARKLE_DOWNLOAD_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("取不到 Sparkle 的命令行工具", result.stderr)
        self.assertEqual(self.builds(), [])

    # --publish (DKS-502).

    def test_publish_uploads_every_artifact_to_a_draft_then_makes_it_the_latest_release(self):
        self.add_key()
        result = self.release("--publish")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        published = self.published()
        self.assertEqual(sorted(published["uploads"]), PUBLISHED_FILES)
        self.assertEqual(sorted(published["uploads"]),
                         sorted(item.name for item in self.release_directory().iterdir()))
        [create] = self.calls("gh", "release")[:1]
        self.assertEqual(create[:4], ["gh", "release", "create", TAG])
        options = create[4:create.index("--")]
        self.assertEqual(options[:7], ["--repo", "dkeepersun/MacDesktop", "--draft", "--target", tools.COMMIT,
                                       "--title", f"2.3.4（{BUILD}）"])
        self.assertEqual(self.calls("gh", "release")[1:], [
            ["gh", "release", "edit", TAG, "--repo", "dkeepersun/MacDesktop", "--draft=false", "--latest"],
        ])
        # Without --notes: the commit titles since the previous tag, fetched from GitHub first.
        self.assertEqual(published["notes"], f"{tools.PREVIOUS_TAG} 以来的变更：\n\n"
                         + "".join(f"- {title}\n" for title in tools.COMMIT_TITLES))
        self.assertEqual(len(self.calls("git", "-C")), len(self.calls("git")))
        [fetch] = [index for index, call in enumerate(self.calls()) if call[:1] + call[3:] == [
            "git", "fetch", "--quiet", "--tags", "origin"]]
        self.assertLess(fetch, self.calls().index(self.builds()[0]))
        appcast = (self.release_directory() / "appcast-host.xml").read_text()
        self.assertIn(tools.COMMIT_TITLES[0], appcast)
        self.assertIn(f"https://github.com/dkeepersun/MacDesktop/releases/tag/{TAG}", result.stdout)

    def test_publish_uses_the_notes_file_for_the_release_and_the_appcasts(self):
        self.add_key()
        notes = self.root / "notes.md"
        notes.write_text("- 主机空闲时自动更新\n")
        result = self.release("--publish", "--notes", notes)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.published()["notes"], "- 主机空闲时自动更新\n")
        for app in ("host", "controller"):
            text = (self.release_directory() / f"appcast-{app}.xml").read_text()
            [item] = ElementTree.fromstring(text).findall("./channel/item")
            self.assertEqual(item.findtext("description"), "- 主机空闲时自动更新\n")
        self.assertEqual(self.calls("git", "-C")[0][3:], ["rev-parse", "--short", "HEAD"])
        self.assertFalse(any(call[3] in ("fetch", "describe", "log") for call in self.calls("git")))

    def test_first_release_without_a_previous_tag_says_so(self):
        self.add_key()
        result = self.release("--publish", TEST_PREVIOUS_TAG="")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.published()["notes"], "首个自动更新版本，提交 ab123cd。\n")

    def test_publish_checks_everything_before_building(self):
        cases = {
            "no private key": ({}, False, "先运行 scripts/setup-update-signing.sh"),
            "gh logged out": ({"TEST_GH_LOGGED_OUT": "1"}, True, "gh auth login"),
            "dirty worktree": ({"TEST_GIT_STATUS": " M scripts/release.sh\n?? notes.txt\n"}, True,
                               "工作区有未提交的改动或未跟踪的文件，发布只能从干净的提交构建。先提交或清理： \n"
                               " M scripts/release.sh\n?? notes.txt"),
            "commit not on GitHub": ({"TEST_COMMIT_NOT_PUSHED": "1"}, True, "git push"),
            "tag exists": ({"TEST_TAG_EXISTS": "1"}, True, f"tag {TAG} 已存在"),
        }
        for name, (env, key, message) in cases.items():
            with self.subTest(name):
                (self.root / "calls.jsonl").unlink(missing_ok=True)
                (self.root / "keychain.json").unlink(missing_ok=True)
                shutil.rmtree(self.root / "dist", ignore_errors=True)
                if key:
                    self.add_key()
                result = self.release("--publish", **env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                self.assertEqual(self.builds(), [])
                self.assertEqual(self.calls("gh", "release"), [])
                self.assertFalse((self.root / "dist/releases/2.3.4").exists())

    def test_a_failed_upload_leaves_a_draft_and_says_how_to_finish(self):
        self.add_key()
        result = self.release("--publish", TEST_UPLOAD_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"gh release upload {TAG} --repo dkeepersun/MacDesktop --clobber", result.stderr)
        self.assertIn(f"gh release edit {TAG} --repo dkeepersun/MacDesktop --draft=false --latest", result.stderr)
        self.assertEqual([call[2] for call in self.calls("gh", "release")], ["create"])

    def test_publish_refuses_a_release_directory_with_other_files(self):
        # A file the upload list does not name would be checksummed but never uploaded.
        self.add_key()
        result = self.release("--publish", TEST_EXTRA_ARTIFACT="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("要上传的清单不一致", result.stderr)
        self.assertEqual(self.calls("gh", "release"), [])

    def test_usage(self):
        notes = self.root / "notes.md"
        notes.write_text("notes\n")
        for args in (["--notes", notes], ["--ci", self.root / "out", "--publish"], ["--publish", "--notes"],
                     ["--unknown"]):
            with self.subTest(args=args):
                result = self.release(*args)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn("Usage:", result.stderr)
        result = self.release("--publish", "--notes", self.root / "missing.md")
        self.assertEqual(result.returncode, 1)
        self.assertIn("发行说明文件不存在", result.stderr)
        self.assertEqual(self.calls(), [])


class CleanWorktreeTest(unittest.TestCase):
    def test_agent_tooling_on_the_release_mac_does_not_block_publishing(self):
        # release.sh --publish refuses untracked files. These live only on dk's Mac and are never committed
        # (DKS-505).
        for path in (".claude/ops/runbook.md", ".claude/skills/example"):
            with self.subTest(path):
                result = subprocess.run(["git", "-C", REPO, "check-ignore", "--no-index", "--quiet", path])
                self.assertEqual(result.returncode, 0, f"{path} is not ignored")
        # The project's agent skills are committed instead, so they are never untracked either.
        for path in (".agents/skills", "skills-lock.json"):
            with self.subTest(path):
                tracked = subprocess.run(["git", "-C", REPO, "ls-files", "--error-unmatch", path],
                                         capture_output=True)
                self.assertEqual(tracked.returncode, 0, f"{path} is not tracked")


class CheckAppcastTest(unittest.TestCase):
    """scripts/check_appcast.py against an appcast the real generate_appcast of Sparkle 2.10.1 wrote, signed with
    a throwaway test key, for a 10471-byte MacDesktop-Host-2.3.4-202601020304.zip."""

    FIXTURE = REPO / "scripts/fixtures/sparkle-2.10.1-appcast.xml"

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="appcast test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.archive = self.root / f"MacDesktop-Host-2.3.4-{BUILD}.zip"
        self.archive.write_bytes(b"\0" * 10471)
        self.appcast = self.root / "appcast-host.xml"
        self.appcast.write_text(self.FIXTURE.read_text())

    def check(self, version="2.3.4", build=BUILD, prefix=DOWNLOADS):
        return check_appcast.check(self.appcast, self.archive, version, build, prefix)

    def edit(self, old, new):
        text = self.appcast.read_text()
        self.assertIn(old, text)
        self.appcast.write_text(text.replace(old, new))

    def test_accepts_what_generate_appcast_wrote_and_returns_the_archive_signature(self):
        self.assertTrue(self.check().startswith("H0EfeyQVfNXECtmx"))

    def test_rejects_swapped_versions(self):
        with self.assertRaisesRegex(check_appcast.AppcastError, "版本应为"):
            self.check(version=BUILD, build="2.3.4")

    def test_rejects_another_release_s_download_address(self):
        with self.assertRaisesRegex(check_appcast.AppcastError, "下载地址"):
            self.check(prefix=DOWNLOADS.replace(BUILD, "202601020305"))

    def test_rejects_an_archive_of_another_size(self):
        self.archive.write_bytes(b"\0" * 10)
        with self.assertRaisesRegex(check_appcast.AppcastError, "长度"):
            self.check()

    def test_rejects_an_unsigned_archive(self):
        # What generate_appcast writes when the app's SUPublicEDKey does not belong to the private key.
        text = self.appcast.read_text()
        start = text.index(' sparkle:edSignature="')
        self.appcast.write_text(text[:start] + text[text.index('"', start + 22) + 1:])
        with self.assertRaisesRegex(check_appcast.AppcastError, "没有 EdDSA 签名"):
            self.check()

    def test_rejects_an_unsigned_feed(self):
        text = self.appcast.read_text()
        self.appcast.write_text(text[:text.index("<!-- sparkle-signatures:")])
        with self.assertRaisesRegex(check_appcast.AppcastError, "appcast 本身没有签名"):
            self.check()

    def test_rejects_missing_release_notes_and_extra_items(self):
        self.edit("<description", "<ignored")
        self.edit("</description>", "</ignored>")
        with self.assertRaisesRegex(check_appcast.AppcastError, "没有发行说明"):
            self.check()
        self.appcast.write_text(self.FIXTURE.read_text())
        self.edit("<item>", "<item><title>old</title></item><item>")
        with self.assertRaisesRegex(check_appcast.AppcastError, "实际有 2 项"):
            self.check()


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


class DebugEntitlementTest(unittest.TestCase):
    """scripts/check_app_bundle.py refuses a bundle in which any code allows a debugger to attach (DKS-646).
    The bundle is laid out like the real apps and signed ad hoc with the real codesign; no keychain is used."""

    ENTITLEMENT = "com.apple.security.get-task-allow"
    # Every piece of code in a release app: the app, Sparkle's helpers and framework, and WebRTC.
    CODE = ("MacDesktop Host.app", "Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate",
            "Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app", "Contents/Frameworks/Sparkle.framework",
            "Contents/Frameworks/WebRTC.framework")

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="entitlement test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.app = self.root / "MacDesktop Host.app"

    def executable(self, path):
        path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(Path("/usr/bin/true"), path)

    def info(self, path, identifier, executable, kind):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(plistlib.dumps({"CFBundleIdentifier": identifier, "CFBundleExecutable": executable,
                                         "CFBundlePackageType": kind}))

    def framework(self, name, version):
        framework = self.app / f"Contents/Frameworks/{name}.framework"
        self.executable(framework / f"Versions/{version}/{name}")
        self.info(framework / f"Versions/{version}/Resources/Info.plist", f"test.{name}", name, "FMWK")
        (framework / "Versions/Current").symlink_to(version)
        (framework / name).symlink_to(f"Versions/Current/{name}")
        (framework / "Resources").symlink_to("Versions/Current/Resources")
        return framework

    def build(self, debuggable=(), value=True):
        """Sign the bundle inside out like Xcode and scripts/prepare-embedded-sparkle.sh do. The code named
        in `debuggable` (paths from CODE) gets get-task-allow set to `value`."""
        entitlements = self.root / "debug.plist"
        entitlements.write_bytes(plistlib.dumps({self.ENTITLEMENT: value}))
        sparkle = self.framework("Sparkle", "B")
        self.executable(sparkle / "Versions/B/Autoupdate")
        updater = sparkle / "Versions/B/Updater.app"
        self.executable(updater / "Contents/MacOS/Updater")
        self.info(updater / "Contents/Info.plist", "test.Updater", "Updater", "APPL")
        webrtc = self.framework("WebRTC", "A")
        self.executable(self.app / "Contents/MacOS/MacDesktop Host")
        self.info(self.app / "Contents/Info.plist", "test.host", "MacDesktop Host", "APPL")
        for relative, path in ((self.CODE[1], sparkle / "Versions/B/Autoupdate"), (self.CODE[2], updater),
                               (self.CODE[3], sparkle), (self.CODE[4], webrtc), (self.CODE[0], self.app)):
            extra = ["--entitlements", entitlements] if relative in debuggable else []
            subprocess.run(["codesign", "--force", "--sign", "-", "--options", "runtime", *extra, path],
                           check=True, capture_output=True, timeout=30)

    def check(self):
        import check_app_bundle
        return check_app_bundle.check_no_debug_entitlement(self.app)

    def test_accepts_a_bundle_without_get_task_allow(self):
        self.build()
        self.check()

    def test_accepts_get_task_allow_set_to_false(self):
        self.build(debuggable=self.CODE, value=False)
        self.check()

    def test_refuses_get_task_allow_on_any_code_in_the_bundle(self):
        # Not only the app itself: Sparkle's helpers and the embedded frameworks are checked too.
        for relative in self.CODE:
            with self.subTest(relative):
                shutil.rmtree(self.app, ignore_errors=True)
                self.build(debuggable=[relative])
                with self.assertRaises(ValueError) as raised:
                    self.check()
                self.assertIn(self.ENTITLEMENT, str(raised.exception))
                named = ("MacDesktop Host.app/Contents/MacOS/MacDesktop Host" if relative == self.CODE[0]
                         else f"MacDesktop Host.app/{relative}")
                self.assertIn(named, str(raised.exception))
                # Only the code that carries it is named.
                self.assertEqual(str(raised.exception).count(self.ENTITLEMENT), 1, raised.exception)

    def test_refuses_unsigned_code(self):
        # Code that codesign cannot read entitlements from is not waved through.
        self.build()
        subprocess.run(["codesign", "--remove-signature",
                        self.app / "Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"],
                       check=True, capture_output=True, timeout=30)
        with self.assertRaises(ValueError) as raised:
            self.check()
        self.assertIn("Autoupdate", str(raised.exception))

    def test_the_command_line_check_fails(self):
        self.build(debuggable=[self.CODE[0]])
        result = subprocess.run([sys.executable, REPO / "scripts/check_app_bundle.py", "--debug-entitlements",
                                 self.app], capture_output=True, text=True, timeout=60)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(self.ENTITLEMENT, result.stderr)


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
