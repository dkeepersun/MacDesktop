"""Drive the local Go service installer with a disposable home and launchctl."""

import argparse
import json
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
    release = None

    def setUp(self):
        parent = self.release.parent if self.release else None
        temporary = tempfile.TemporaryDirectory(prefix="server install & ", dir=parent)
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
        scripts = self.release or REPO / "scripts"
        return subprocess.run([scripts / script, *args], env=self.env,
                              capture_output=True, text=True, timeout=30)

    def install(self, *args):
        return self.run_script("install-macos-server.sh", self.source, *args)

    def uninstall(self):
        return self.run_script("uninstall-macos-server.sh")

    def test_install_upgrade_and_uninstall_keep_logs(self):
        def install():
            if self.release:
                return self.run_script("install-macos-server.sh")
            return self.install()

        source = self.release / "mac-desktop-server" if self.release else self.source
        result = install()
        self.assertEqual(result.returncode, 0, result.stderr)
        config = json.loads(subprocess.check_output(
            ["plutil", "-convert", "json", "-o", "-", self.agent],
        ))
        self.assertEqual(config["Label"], LABEL)
        self.assertEqual(config["ProgramArguments"], [str(self.binary)])
        self.assertIs(config["RunAtLoad"], True)
        self.assertIs(config["KeepAlive"], True)
        self.assertEqual(config["StandardOutPath"], str(self.log))
        self.assertEqual(config["StandardErrorPath"], str(self.log))
        self.assertTrue(os.access(self.binary, os.X_OK))
        self.assertEqual(self.binary.read_bytes(), source.read_bytes())

        self.log.write_text("first version\n")
        config["ProgramArguments"].extend(["-listen", "127.0.0.1:1234"])
        self.agent.write_bytes(plistlib.dumps(config))
        self.binary.write_text("#!/bin/sh\n# old build\nexit 0\n")
        result = install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.binary.read_bytes(), source.read_bytes())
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
                         ["bootstrap", "kickstart", "bootout", "bootstrap", "kickstart", "bootout"])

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
                         ["bootstrap", "kickstart", "bootout", "bootstrap"])

    def test_failed_binary_replacement_reloads_the_untouched_installation(self):
        self.assertEqual(self.install().returncode, 0)
        before = self.binary.read_bytes()
        config = self.agent.read_bytes()
        self.source.write_text("#!/bin/sh\n# update\n")
        move = self.home / "bin/mv"
        move.write_text("""#!/bin/bash
if [[ ${!#} == "$HOME/Library/Application Support/mac-desktop-server/mac-desktop-server" ]]; then
    echo "Binary replacement failed" >&2
    exit 1
fi
exec /bin/mv "$@"
""")
        move.chmod(0o755)

        result = self.install()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Binary replacement failed", result.stderr)
        self.assertEqual(self.binary.read_bytes(), before)
        self.assertEqual(self.agent.read_bytes(), config)
        self.assertTrue((self.home / "running").exists())

    def test_install_and_uninstall_ignore_an_abandoned_lock(self):
        self.agent.parent.mkdir(parents=True)
        (self.agent.parent / f".{LABEL}.install").mkdir()

        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / "running").exists())
        result = self.uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.agent.exists())
        self.assertFalse(self.binary.exists())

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
    assert target == domain and args == [str(home / f"Library/LaunchAgents/{label}.plist")], sys.argv
    assert not running.exists()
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
elif command == "kickstart":
    assert target == job and not args and running.exists(), sys.argv
elif command == "bootout":
    assert target == job and not args and running.exists(), sys.argv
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
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--release", type=Path)
    options, arguments = parser.parse_known_args()
    if options.release:
        ServerInstallTest.release = options.release.resolve()
        arguments.append("ServerInstallTest.test_install_upgrade_and_uninstall_keep_logs")
    unittest.main(argv=[sys.argv[0], *arguments])
