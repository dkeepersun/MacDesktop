"""Exercise scripts/setup-update-signing.sh and scripts/sparkle_tools.py without a real keychain or network (DKS-502).

The setup script runs against a copy of macOS/Config/Updates.xcconfig and the fake Sparkle generate_keys from
release_test_tools, whose "login keychain" is a JSON file in the test's temporary directory. No EdDSA key is
created and nothing is written to a real keychain. sparkle_tools.py unpacks a test archive served by curl from a
file:// URL into a temporary download cache.
"""

import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

import cached_download
import release_test_tools as tools
import sparkle_tools

REPO = Path(__file__).resolve().parents[1]
XCCONFIG = "macOS/Config/Updates.xcconfig"
# A fake private key whose fake public key contains "///".
SLASHES_KEY = "key 3947"


def xcode_value(xcconfig, name="SPARKLE_PUBLIC_ED_KEY"):
    """The value Xcode gives `name` in the text of an xcconfig: "//" starts a comment, "$()" expands to nothing."""
    for line in xcconfig.splitlines():
        setting, equals, value = line.split("//", 1)[0].partition("=")
        if equals and setting.strip() == name:
            return value.replace("$()", "").strip()
    return None


class SetupUpdateSigningTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="update signing test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        (self.root / "scripts").mkdir()
        shutil.copy2(REPO / "scripts/setup-update-signing.sh", self.root / "scripts")
        (self.root / "scripts/sparkle_tools.py").write_text(tools.SPARKLE_TOOLS)
        self.xcconfig = self.root / XCCONFIG
        self.xcconfig.parent.mkdir(parents=True)
        # The repository's file as it was before the first key, plus a line around it, which must survive.
        before_first_key = re.sub(r"(?m)^(SPARKLE_PUBLIC_ED_KEY =).*$", r"\1", (REPO / XCCONFIG).read_text())
        self.original = "// Sparkle\n" + before_first_key + "OTHER_SETTING = 1\n"
        self.xcconfig.write_text(self.original)
        tools.install(self.root / "bin", sys.executable)
        self.env = {**os.environ, "PATH": f"{self.root / 'bin'}:{os.environ['PATH']}", "TEST_ROOT": str(self.root)}

    def setup(self, *args, **env):
        # The usual umask, which would let a file the script does not protect be readable by others.
        return subprocess.run(["bash", self.root / "scripts/setup-update-signing.sh", *args],
                              env={**self.env, **env}, capture_output=True, text=True, timeout=60,
                              preexec_fn=lambda: os.umask(0o022))

    def calls(self, tool):
        """The arguments of each call to `tool` after `--account <the project's account>`, which every call
        must start with: the key never goes to Sparkle's shared default account."""
        log = self.root / "calls.jsonl"
        calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        calls = [call[1:] for call in calls if call[0] == tool]
        for call in calls:
            self.assertEqual(call[:2], ["--account", tools.ACCOUNT], call)
        return [call[2:] for call in calls]

    def keychain(self):
        """The project's item in the fake login keychain, if any."""
        items = tools.keychain_items(self.root)
        return {"private": items[tools.ACCOUNT]} if tools.ACCOUNT in items else None

    def expected_xcconfig(self, key):
        return self.original.replace("SPARKLE_PUBLIC_ED_KEY =\n", f"SPARKLE_PUBLIC_ED_KEY = {key}\n")

    def test_repository_has_only_the_public_key_line(self):
        # The key dk generated (PR #188). Changing it means every installed app must be reinstalled by hand.
        text = (REPO / XCCONFIG).read_text()
        self.assertEqual(len(text.splitlines()), 1, text)
        self.assertRegex(xcode_value(text), r"^[A-Za-z0-9+/]{43}=$")

    def test_creates_the_key_once_and_writes_its_public_key_into_the_one_line(self):
        result = self.setup()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        key = tools.public_key("new test key")
        self.assertEqual(self.keychain(), {"private": "new test key"})
        self.assertEqual(self.xcconfig.read_text(), self.expected_xcconfig(key))
        self.assertEqual(self.calls("generate_keys"), [["-p"], [], ["-p"]])
        self.assertIn("已生成新的私钥", result.stdout)
        self.assertIn("git add macOS/Config/Updates.xcconfig", result.stdout)
        # The backup and restore commands, and the Sparkle commands they stand for.
        self.assertIn("setup-update-signing.sh --export <文件>", result.stdout)
        self.assertIn(f"generate_keys --account {tools.ACCOUNT} -x <文件>", result.stdout)
        self.assertIn("setup-update-signing.sh --import <文件>", result.stdout)
        self.assertIn(f"generate_keys --account {tools.ACCOUNT} -f <文件>", result.stdout)
        self.assertIn("不要放在 iCloud Drive、桌面或文稿目录里", result.stdout)
        self.assertNotIn("new test key", result.stdout + result.stderr)

    def test_another_project_s_key_in_sparkle_s_default_account_is_not_used(self):
        tools.add_key(self.root, "another project's key", account="ed25519")
        result = self.setup()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("已生成新的私钥", result.stdout)
        self.assertEqual(tools.keychain_items(self.root),
                         {"ed25519": "another project's key", tools.ACCOUNT: "new test key"})
        self.assertEqual(self.xcconfig.read_text(), self.expected_xcconfig(tools.public_key("new test key")))

    def test_an_existing_key_is_kept_and_a_second_run_changes_nothing(self):
        key = tools.add_key(self.root, "existing key")
        result = self.setup()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("不重新生成", result.stdout)
        self.assertEqual(self.calls("generate_keys"), [["-p"]])
        self.assertEqual(self.keychain(), {"private": "existing key"})
        self.assertEqual(self.xcconfig.read_text(), self.expected_xcconfig(key))

        again = self.setup()
        self.assertEqual(again.returncode, 0, again.stdout + again.stderr)
        self.assertIn("已经是这个公钥，不用改", again.stdout)
        self.assertEqual(self.xcconfig.read_text(), self.expected_xcconfig(key))
        self.assertNotIn([], self.calls("generate_keys"))

    def test_a_different_committed_public_key_is_not_overwritten(self):
        committed = tools.public_key("the key the apps were built with")
        self.xcconfig.write_text(f"SPARKLE_PUBLIC_ED_KEY = {committed}\n")
        tools.add_key(self.root, "another Mac's key")
        result = self.setup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"已经有另一个公钥 {committed}", result.stderr)
        self.assertIn("--import <备份文件>", result.stderr)
        self.assertEqual(self.xcconfig.read_text(), f"SPARKLE_PUBLIC_ED_KEY = {committed}\n")

    def test_a_public_key_with_slashes_is_written_so_xcode_reads_it_whole(self):
        # About 1 in 100 base64 keys contains "//", which Xcode reads as the start of a comment: written bare,
        # the apps would get a key cut short there and generate_appcast would silently leave the archives
        # unsigned (DKS-505).
        key = tools.public_key(SLASHES_KEY)
        self.assertIn("///", key)
        result = self.setup(TEST_NEW_PRIVATE_KEY=SLASHES_KEY)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        line = f"SPARKLE_PUBLIC_ED_KEY = {key.replace('///', '/$()/$()/')}\n"
        self.assertEqual(self.xcconfig.read_text(), self.original.replace("SPARKLE_PUBLIC_ED_KEY =\n", line))
        self.assertEqual(xcode_value(self.xcconfig.read_text()), key)
        self.assertIn("/$()/", result.stdout)

        again = self.setup()
        self.assertEqual(again.returncode, 0, again.stdout + again.stderr)
        self.assertIn("已经是这个公钥，不用改", again.stdout)

    def test_without_the_line_nothing_is_written(self):
        self.xcconfig.write_text("OTHER_SETTING = 1\n")
        tools.add_key(self.root)
        result = self.setup()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("没有 SPARKLE_PUBLIC_ED_KEY 这一行", result.stderr)
        self.assertEqual(self.xcconfig.read_text(), "OTHER_SETTING = 1\n")

    def test_export_writes_a_private_file_and_never_overwrites(self):
        tools.add_key(self.root, "exported key")
        backup = self.root / "backup.txt"
        result = self.setup("--export", backup)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(backup.read_text(), "exported key")
        self.assertEqual(backup.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.calls("generate_keys")[-1], ["-x", str(backup)])
        self.assertNotIn("exported key", result.stdout + result.stderr)
        # generate_keys writes the file under umask 077, so it is never readable by others, even briefly.
        self.assertEqual((self.root / "export-umask").read_text(), oct(0o077))

        again = self.setup("--export", backup)
        self.assertNotEqual(again.returncode, 0)
        self.assertIn("已经存在，不覆盖", again.stderr)

    def test_export_without_a_key_fails(self):
        result = self.setup("--export", self.root / "backup.txt")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("没有可导出的", result.stderr)
        self.assertFalse((self.root / "backup.txt").exists())

    def test_import_restores_the_backup_and_writes_its_public_key(self):
        backup = self.root / "backup.txt"
        backup.write_text("backed up key")
        result = self.setup("--import", backup)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.keychain(), {"private": "backed up key"})
        self.assertEqual(self.calls("generate_keys"), [["-p"], ["-f", str(backup)], ["-p"]])
        self.assertEqual(self.xcconfig.read_text(), self.expected_xcconfig(tools.public_key("backed up key")))

    def test_import_matches_the_committed_public_key(self):
        key = tools.public_key("backed up key")
        self.xcconfig.write_text(f"SPARKLE_PUBLIC_ED_KEY = {key}\n")
        backup = self.root / "backup.txt"
        backup.write_text("backed up key")
        result = self.setup("--import", backup)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("已经是这个公钥", result.stdout)

    def test_import_refuses_when_the_keychain_already_has_a_key(self):
        tools.add_key(self.root, "current key")
        backup = self.root / "backup.txt"
        backup.write_text("backed up key")
        result = self.setup("--import", backup)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("已经有私钥", result.stderr)
        self.assertEqual(self.keychain(), {"private": "current key"})
        self.assertNotIn(["-f", str(backup)], self.calls("generate_keys"))

    def test_a_keychain_that_refuses_access_creates_imports_and_exports_nothing(self):
        # DKS-680: a locked keychain or a "Deny" click is not a missing key: creating or importing a second
        # key then would leave the committed public key without its private key.
        tools.add_key(self.root, "existing key")
        backup = self.root / "backup.key"
        backup.write_text("backed up key")
        for args in ([], ["--export", str(self.root / "export.key")], ["--import", str(backup)]):
            with self.subTest(args=args):
                result = self.setup(*args, TEST_KEYCHAIN_DENIED="1")
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"读不了登录钥匙串里本项目（账户 {tools.ACCOUNT}）的 Sparkle EdDSA 私钥",
                              result.stderr)
                self.assertIn("Access denied. Can't check existing keys in the keychain.", result.stderr)
                self.assertIn("始终允许", result.stderr)
                self.assertEqual(self.calls("generate_keys")[-1], ["-p"])
                self.assertNotIn("钥匙串里没有", result.stdout + result.stderr)
                self.assertNotIn([], self.calls("generate_keys"))
                self.assertEqual(self.keychain(), {"private": "existing key"})
                self.assertEqual(self.xcconfig.read_text(), self.original)
                self.assertFalse((self.root / "export.key").exists())

    def test_without_sparkle_tools_nothing_happens(self):
        result = self.setup(TEST_SPARKLE_DOWNLOAD_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("取不到 Sparkle 的命令行工具", result.stderr)
        self.assertEqual(self.calls("generate_keys"), [])
        self.assertEqual(self.xcconfig.read_text(), self.original)

    def test_usage(self):
        for args in (["--export"], ["--import"], ["--unknown"], ["--export", "a", "b"]):
            with self.subTest(args=args):
                result = self.setup(*args)
                self.assertEqual(result.returncode, 2)
                self.assertIn("Usage:", result.stderr)


class SparkleToolsPinTest(unittest.TestCase):
    def test_the_pinned_tools_are_the_sparkle_release_the_apps_link(self):
        project = (REPO / "macOS/RemoteDesktop.xcodeproj/project.pbxproj").read_text()
        [requirement] = re.findall(
            r'XCRemoteSwiftPackageReference "Sparkle" \*/ = \{.*?kind = exactVersion;\s*version = ([\d.]+);',
            project, re.DOTALL)
        self.assertEqual(sparkle_tools.VERSION, requirement)
        resolved = json.loads((REPO / "macOS/RemoteDesktop.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/"
                                      "Package.resolved").read_text())
        [sparkle] = [pin for pin in resolved["pins"] if pin["identity"] == "sparkle"]
        self.assertEqual(sparkle["state"]["version"], sparkle_tools.VERSION)
        self.assertEqual(sparkle_tools.URL, "https://github.com/sparkle-project/Sparkle/releases/download/"
                         f"{sparkle_tools.VERSION}/Sparkle-for-Swift-Package-Manager.zip")
        self.assertRegex(sparkle_tools.SHA256, r"^[0-9a-f]{64}$")


class SparkleToolsTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="sparkle tools test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w") as archive:
            for name in ("generate_keys", "generate_appcast", "sign_update", "BinaryDelta"):
                archive.writestr(f"bin/{name}", f"#!/bin/sh\necho {name}\n")
            archive.writestr("Sparkle.xcframework/Info.plist", "")
        self.archive = self.root / "Sparkle-for-Swift-Package-Manager.zip"
        self.archive.write_bytes(buffer.getvalue())
        for patch in (mock.patch.dict(os.environ, {cached_download.CACHE_ENVIRONMENT: str(self.root / "cache")}),
                      mock.patch.object(cached_download, "RETRY_DELAY", 0),
                      mock.patch.object(sparkle_tools, "URL", self.archive.as_uri())):
            patch.start()
            self.addCleanup(patch.stop)

    def test_unpacks_the_three_tools_executable(self):
        sha256 = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        with mock.patch.object(sparkle_tools, "SHA256", sha256):
            self.assertEqual(sparkle_tools.main([str(self.root / "tools")]), 0)
        tools_directory = self.root / "tools"
        self.assertEqual(sorted(path.name for path in tools_directory.iterdir()),
                         ["generate_appcast", "generate_keys", "sign_update"])
        output = subprocess.run([tools_directory / "generate_appcast"], capture_output=True, text=True, check=True)
        self.assertEqual(output.stdout, "generate_appcast\n")
        # Kept in the download cache (.cache/downloads by default) for the next release.
        self.assertTrue(cached_download.cached_path(sparkle_tools.CACHE_NAME, sha256).is_file())

    def test_a_checksum_mismatch_unpacks_nothing(self):
        with mock.patch("sys.stderr", new_callable=io.StringIO) as stderr:
            self.assertEqual(sparkle_tools.main([str(self.root / "tools")]), 1)
        self.assertIn(f"Sparkle {sparkle_tools.VERSION} 的命令行工具取不到", stderr.getvalue())
        self.assertIn(f"expected {sparkle_tools.SHA256}", stderr.getvalue())
        self.assertFalse((self.root / "tools").exists())
        self.assertFalse(cached_download.cached_path(sparkle_tools.CACHE_NAME, sparkle_tools.SHA256).exists())


if __name__ == "__main__":
    unittest.main()
