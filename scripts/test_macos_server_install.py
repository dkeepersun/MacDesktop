"""Drive the local Go service installer with a disposable home and launchctl."""

import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
LABEL = "com.dkeepersun.macdesktop.server"


class ServerInstallTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="server install & ")
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.agent = self.home / f"Library/LaunchAgents/{LABEL}.plist"
        self.binary = self.home / "Library/Application Support/mac-desktop-server/mac-desktop-server"
        self.log = self.home / "Library/Logs/mac-desktop-server.log"
        commands = self.home / "bin"
        commands.mkdir()
        tool = commands / "launchctl"
        tool.write_text(f"#!{sys.executable}\n" + LAUNCHCTL)
        tool.chmod(0o755)
        (commands / "sleep").symlink_to("/usr/bin/true")
        self.env = {**os.environ, "HOME": str(self.home), "PATH": f"{commands}:{os.environ['PATH']}"}
        self.source = self.home / "new server"
        self.source.write_text("#!/bin/sh\nexit 0\n")
        self.source.chmod(0o755)

    def run_script(self, script, *args):
        return subprocess.run(["bash", REPO / "scripts" / script, *args], env=self.env,
                              capture_output=True, text=True, timeout=30)

    def install(self, *args):
        return self.run_script("install-macos-server.sh", self.source, *args)

    def uninstall(self):
        return self.run_script("uninstall-macos-server.sh")

    def test_install_upgrade_and_uninstall_keep_logs(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        config = plistlib.loads(self.agent.read_bytes())
        self.assertEqual(config["Label"], LABEL)
        self.assertEqual(config["ProgramArguments"][0], str(self.binary))
        self.assertTrue(config["RunAtLoad"])
        self.assertTrue(config["KeepAlive"])
        self.assertEqual(config["StandardOutPath"], str(self.log))
        self.assertEqual(config["StandardErrorPath"], str(self.log))
        self.assertTrue(os.access(self.binary, os.X_OK))

        self.log.write_text("first version\n")
        config["ProgramArguments"].extend(["-listen", "127.0.0.1:1234"])
        self.agent.write_bytes(plistlib.dumps(config))
        self.source.write_text("#!/bin/sh\n# updated\nexit 0\n")
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.binary.read_bytes(), self.source.read_bytes())
        self.assertEqual(plistlib.loads(self.agent.read_bytes())["ProgramArguments"],
                         [str(self.binary), "-listen", "127.0.0.1:1234"])
        saved_log = self.log.read_text()
        self.assertTrue(saved_log.startswith("first version\n"))

        for _ in range(2):
            result = self.uninstall()
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.agent.exists())
        self.assertFalse(self.binary.exists())
        self.assertEqual(self.log.read_text(), saved_log)
        self.assertEqual((self.home / "events").read_text().splitlines(),
                         ["bootstrap", "bootout", "bootstrap", "bootout"])

    def test_failed_upgrade_restores_the_previous_service(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        before = self.binary.read_bytes()
        self.source.write_text("#!/bin/sh\n# update\n")
        (self.home / "fail-bootstrap").touch()

        result = self.install()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.binary.read_bytes(), before)
        self.assertTrue((self.home / "running").exists())
        self.assertEqual((self.home / "events").read_text().splitlines(),
                         ["bootstrap", "bootout", "bootstrap"])

    def test_interrupted_stop_restores_the_previous_service(self):
        self.assertEqual(self.install().returncode, 0)
        before = self.binary.read_bytes()
        config = self.agent.read_bytes()
        self.source.write_text("#!/bin/sh\n# update\n")

        for change in (self.install, self.uninstall):
            with self.subTest(change=change.__name__):
                (self.home / "interrupt-bootout").touch()
                result = change()
                self.assertEqual(result.returncode, 143, result.stderr)
                self.assertTrue((self.home / "running").exists())
                self.assertEqual(self.binary.read_bytes(), before)
                self.assertEqual(self.agent.read_bytes(), config)

    def test_failed_listener_startup_restores_the_previous_service(self):
        self.assertEqual(self.install().returncode, 0)
        before = self.binary.read_bytes()
        self.source.write_text("#!/bin/sh\n# failed listener\n")
        (self.home / "fail-listener").touch()

        result = self.install()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.binary.read_bytes(), before)
        self.assertTrue((self.home / "running").exists())


LAUNCHCTL = r"""
import os
from pathlib import Path
import plistlib
import signal
import sys

home = Path(os.environ["HOME"])
running = home / "running"
events = home / "events"
label = "com.dkeepersun.macdesktop.server"
command, target, *args = sys.argv[1:]
domain = f"gui/{os.getuid()}"
job = f"{domain}/{label}"
if command == "print":
    if target == job and running.exists():
        print(f"{job} = {{\n\tstate = running\n}}")
    elif target != domain:
        sys.exit(1)
elif command == "bootstrap":
    assert target == domain and not running.exists(), (target, args)
    failure = home / "fail-bootstrap"
    if failure.exists():
        failure.unlink()
        sys.exit(1)
    payload = plistlib.loads(Path(args[0]).read_bytes())
    assert payload["Label"] == label and os.access(payload["ProgramArguments"][0], os.X_OK), payload
    running.touch()
    failure = home / "fail-listener"
    if failure.exists():
        failure.unlink()
    else:
        with Path(payload["StandardErrorPath"]).open("a") as log:
            log.write("signaling listening on http://127.0.0.1:8080\n")
elif command == "bootout":
    assert target == job and running.exists(), target
    running.unlink()
    interruption = home / "interrupt-bootout"
    if interruption.exists():
        interruption.unlink()
        os.kill(os.getppid(), signal.SIGTERM)
else:
    raise AssertionError(sys.argv)
if command != "print":
    with events.open("a") as file:
        file.write(command + "\n")
"""


if __name__ == "__main__":
    unittest.main()
