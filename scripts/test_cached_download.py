"""Exercise scripts/cached_download.py and the icon check against a fake curl, with no network (DKS-563).

The fake curl logs every call and answers from a plan: `fail` exits like curl did on CI, `bad` writes the wrong
bytes, `ok` writes the expected payload. A call the plan does not cover fails the test.
"""

import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import cached_download
import generate_app_icons

REPO = Path(__file__).resolve().parents[1]
PAYLOAD = b"pinned release asset\n"
SHA256 = hashlib.sha256(PAYLOAD).hexdigest()
URL = "https://example.invalid/releases/tool.tar.xz"

FAKE_CURL = """#!/usr/bin/env python3
import os, sys
from pathlib import Path
root = Path(os.environ["FAKE_CURL_ROOT"])
args = sys.argv[1:]
with (root / "calls").open("a") as log:
    print(args[-1], file=log)
(root / "arguments").write_text(" ".join(args))
plan = (root / "plan").read_text().split() if (root / "plan").exists() else []
calls = len((root / "calls").read_text().splitlines())
outcome = plan[calls - 1] if calls <= len(plan) else "unplanned"
if outcome == "fail":
    print("curl: (56) The requested URL returned error: 618", file=sys.stderr)
    sys.exit(56)
if outcome == "unplanned":
    print("curl: unexpected network access", file=sys.stderr)
    sys.exit(7)
data = (root / "payload").read_bytes() if outcome == "ok" else b"truncated"
Path(args[args.index("--output") + 1]).write_bytes(data)
"""


class FakeCurlTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="cached download test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.cache = self.root / "cache"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        curl = bin_dir / "curl"
        curl.write_text(FAKE_CURL)
        curl.chmod(0o755)
        (self.root / "payload").write_bytes(PAYLOAD)
        (self.root / "calls").touch()
        environment = {
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "FAKE_CURL_ROOT": str(self.root),
            cached_download.CACHE_ENVIRONMENT: str(self.cache),
        }
        patcher = mock.patch.dict(os.environ, environment)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.sleeps = []
        sleeper = mock.patch.object(cached_download.time, "sleep", self.sleeps.append)
        sleeper.start()
        self.addCleanup(sleeper.stop)

    def plan(self, *outcomes):
        (self.root / "plan").write_text("\n".join(outcomes))

    def calls(self):
        return (self.root / "calls").read_text().splitlines()

    def cached_path(self):
        return cached_download.cached_path("tool.tar.xz", SHA256)

    def leftovers(self):
        return sorted(path.name for path in self.cache.iterdir() if path != self.cached_path())


class CachedDownloadTest(FakeCurlTest):
    def test_a_matching_cached_file_is_used_without_the_network(self):
        self.cache.mkdir()
        self.cached_path().write_bytes(PAYLOAD)

        self.assertEqual(cached_download.fetch("tool.tar.xz", URL, SHA256), PAYLOAD)
        self.assertEqual(self.calls(), [])

    def test_a_first_download_is_cached_and_reused(self):
        self.plan("ok")

        self.assertEqual(cached_download.fetch("tool.tar.xz", URL, SHA256), PAYLOAD)
        self.assertEqual(self.cached_path().read_bytes(), PAYLOAD)
        self.assertEqual(cached_download.fetch("tool.tar.xz", URL, SHA256), PAYLOAD)
        self.assertEqual(self.calls(), [URL])
        self.assertEqual(self.sleeps, [])

    def test_a_cached_file_with_the_wrong_checksum_is_downloaded_again(self):
        self.cache.mkdir()
        self.cached_path().write_bytes(b"damaged")
        self.plan("ok")

        self.assertEqual(cached_download.fetch("tool.tar.xz", URL, SHA256), PAYLOAD)
        self.assertEqual(self.cached_path().read_bytes(), PAYLOAD)
        self.assertEqual(self.calls(), [URL])

    def test_failed_downloads_are_retried_a_few_seconds_apart(self):
        self.plan("fail", "fail", "ok")

        self.assertEqual(cached_download.fetch("tool.tar.xz", URL, SHA256), PAYLOAD)
        self.assertEqual(self.cached_path().read_bytes(), PAYLOAD)
        self.assertEqual(len(self.calls()), 3)
        self.assertEqual(len(self.sleeps), 2)
        for delay in self.sleeps:
            self.assertGreaterEqual(delay, 3)
            self.assertLessEqual(delay, 5)
        self.assertEqual(self.leftovers(), [])

    def test_a_download_with_the_wrong_checksum_is_retried(self):
        self.plan("bad", "ok")

        self.assertEqual(cached_download.fetch("tool.tar.xz", URL, SHA256), PAYLOAD)
        self.assertEqual(self.cached_path().read_bytes(), PAYLOAD)
        self.assertEqual(len(self.calls()), 2)

    def test_three_failed_retries_report_every_attempt(self):
        self.plan("fail", "bad", "fail", "fail")

        with self.assertRaises(cached_download.DownloadError) as raised:
            cached_download.fetch("tool.tar.xz", URL, SHA256)
        message = str(raised.exception)
        self.assertIn(f"Could not download tool.tar.xz from {URL} after 4 attempts", message)
        self.assertIn("attempt 1: curl exit 56: curl: (56) The requested URL returned error: 618", message)
        self.assertIn(f"attempt 2: SHA-256 {hashlib.sha256(b'truncated').hexdigest()}, expected {SHA256}", message)
        self.assertIn("attempt 4: curl exit 56", message)
        self.assertEqual(len(self.calls()), 4)
        self.assertEqual(len(self.sleeps), 3)
        self.assertEqual(self.leftovers(), [])

    def test_curl_gives_up_on_a_stalled_connection(self):
        self.plan("ok")

        cached_download.fetch("tool.tar.xz", URL, SHA256)
        arguments = (self.root / "arguments").read_text().split()
        self.assertEqual(arguments[arguments.index("--connect-timeout") + 1], "15")
        self.assertEqual(arguments[arguments.index("--max-time") + 1], "120")

    def test_the_command_line_writes_the_checked_file_or_a_clear_error(self):
        self.cache.mkdir()
        self.cached_path().write_bytes(PAYLOAD)
        command = [sys.executable, str(REPO / "scripts/cached_download.py"), "tool.tar.xz", URL, SHA256]
        found = subprocess.run(command, capture_output=True, check=True)
        self.assertEqual(found.stdout, PAYLOAD)
        self.assertEqual(self.calls(), [])

        self.cached_path().unlink()
        self.plan("fail", "fail", "fail", "fail")
        environment = os.environ | {"PYTHONPATH": str(self.root / "no-sleep")}
        (self.root / "no-sleep").mkdir()
        # sitecustomize runs before the script and removes the retry delay from this subprocess.
        (self.root / "no-sleep/sitecustomize.py").write_text("import time\ntime.sleep = lambda seconds: None\n")
        failed = subprocess.run(command, capture_output=True, text=True, env=environment)
        self.assertEqual(failed.returncode, 1)
        self.assertEqual(failed.stdout, "")
        self.assertIn("after 4 attempts", failed.stderr)


class IconCheckOfflineTest(FakeCurlTest):
    @classmethod
    def setUpClass(cls):
        # The real renderer from the real cache. scripts/verify.sh runs this after
        # `generate_app_icons.py --check`, which has cached it; run on its own with an empty cache,
        # this one call downloads it.
        cls.release = generate_app_icons.renderer_release()
        cls.archive = cached_download.fetch(*cls.release)

    def test_icon_check_passes_offline_with_a_cached_renderer(self):
        name, _, sha256 = self.release
        self.cache.mkdir()
        cached_download.cached_path(name, sha256).write_bytes(self.archive)

        result = subprocess.run(
            [sys.executable, str(REPO / "scripts/generate_app_icons.py"), "--check"],
            capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
