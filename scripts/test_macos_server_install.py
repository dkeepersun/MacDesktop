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
        self.data = self.home / "Library/Application Support/mac-desktop-server/data"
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

    def run_script(self, action, *args):
        # A server package names the scripts install.sh and uninstall.sh, next to bin/.
        script = (self.release / f"{action}.sh" if self.release
                  else REPO / f"scripts/{action}-macos-server.sh")
        return subprocess.run([script, *args], env=self.env,
                              capture_output=True, text=True, timeout=30)

    def install(self, *args):
        return self.run_script("install", self.source, *args)

    def uninstall(self):
        return self.run_script("uninstall")

    def environment(self):
        return plistlib.loads(self.agent.read_bytes()).get("EnvironmentVariables")

    def write_earlier_install(self, environment=None):
        config = {"Label": LABEL, "ProgramArguments": ["/old/mac-desktop-server", "-listen", ":9090"]}
        if environment is not None:
            config["EnvironmentVariables"] = environment
        self.agent.parent.mkdir(parents=True)
        self.agent.write_bytes(plistlib.dumps(config))

    def test_accounts_stay_in_a_private_data_directory_across_upgrade_and_reinstall(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.environment(), {"MAC_DESKTOP_DATA_DIR": str(self.data)})
        self.assertEqual(self.data.stat().st_mode & 0o777, 0o700)
        self.assertIn(f"Accounts and device data: {self.data}\n", result.stdout)
        self.assertRegex(result.stdout, r"Admin console: http://[^\s/]+:8080/\n")
        self.assertIn("Sign in as admin with the initial password 123qwe and change it", result.stdout)

        # The admin changes the initial password: the Go service saves the admin and the users.
        accounts = self.data / "accounts.json"
        accounts.write_text('{"admin": {"passwordHash": "x"}, "accounts": ["friend"]}')
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("initial password", result.stdout)
        self.assertEqual(self.environment(), {"MAC_DESKTOP_DATA_DIR": str(self.data)})

        result = self.uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"Accounts and device data are retained in {self.data}.\n", result.stdout)
        self.assertEqual(accounts.read_text(), '{"admin": {"passwordHash": "x"}, "accounts": ["friend"]}')

        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(accounts.read_text(), '{"admin": {"passwordHash": "x"}, "accounts": ["friend"]}')
        self.assertNotIn("initial password", result.stdout)

    def test_upgrade_removes_the_unused_owner_setup_code(self):
        # The Go service wrote the owner setup code before the admin opened accounts (ADR 0005); nothing
        # reads it any more (DKS-647).
        self.data.mkdir(parents=True)
        setup_code = self.data / "owner-setup-code"
        setup_code.write_text("ABCD-EFGH-JKLM\n")
        (self.data / "accounts.json").write_text('{"admin": {"passwordHash": "x"}, "accounts": []}')
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(setup_code.exists())
        self.assertEqual((self.data / "accounts.json").read_text(), '{"admin": {"passwordHash": "x"}, "accounts": []}')

    def test_upgrade_adds_the_data_directory_to_an_earlier_in_memory_install(self):
        self.write_earlier_install({})
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.environment(), {"MAC_DESKTOP_DATA_DIR": str(self.data)})
        self.assertEqual(plistlib.loads(self.agent.read_bytes())["ProgramArguments"],
                         [str(self.binary), "-listen", ":9090"])

    def test_upgrade_and_uninstall_keep_a_configured_data_directory(self):
        custom = self.home / "Server Data"
        custom.mkdir()
        self.write_earlier_install({"MAC_DESKTOP_DATA_DIR": str(custom), "MAC_DESKTOP_PORT": "9090"})
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.environment(), {"MAC_DESKTOP_DATA_DIR": str(custom), "MAC_DESKTOP_PORT": "9090"})
        self.assertFalse(self.data.exists())
        self.assertIn("initial password 123qwe", result.stdout)

        (custom / "accounts.json").write_text('{"admin": {}}')
        result = self.uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"Accounts and device data are retained in {custom}.\n", result.stdout)
        self.assertTrue((custom / "accounts.json").exists())

    def test_empty_data_directory_keeps_the_in_memory_setup(self):
        self.write_earlier_install({"MAC_DESKTOP_DATA_DIR": ""})
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.environment(), {"MAC_DESKTOP_DATA_DIR": ""})
        self.assertFalse(self.data.exists())
        self.assertIn("MAC_DESKTOP_DATA_DIR is empty: accounts and device credentials are lost", result.stdout)
        self.assertIn("initial password 123qwe", result.stdout)

    def test_data_directory_that_is_not_a_string_is_rejected_before_anything_changes(self):
        self.write_earlier_install({"MAC_DESKTOP_DATA_DIR": 7})
        before = self.agent.read_bytes()
        result = self.install()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("MAC_DESKTOP_DATA_DIR in", result.stderr)
        self.assertEqual(self.agent.read_bytes(), before)
        self.assertFalse(self.binary.exists())
        self.assertFalse((self.home / "events").exists())

    def test_install_upgrade_and_uninstall_keep_logs(self):
        def install():
            if self.release:
                return self.run_script("install")
            return self.install()

        source = self.release / "bin/mac-desktop-server" if self.release else self.source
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
        self.assertEqual(config["EnvironmentVariables"], {"MAC_DESKTOP_DATA_DIR": str(self.data)})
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
    # The Go service needs its data directory to exist.
    data = payload.get("EnvironmentVariables", {}).get("MAC_DESKTOP_DATA_DIR")
    if data:
        assert Path(data).is_dir(), data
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
