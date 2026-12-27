"""Exercise the deployment entry points without root, systemd or EC2."""

from contextlib import contextmanager, suppress
import os
import re
from pathlib import Path
import hashlib
import shlex
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest

REPO = Path(__file__).resolve().parents[1]
GO_LISTENER = "LISTEN 0 4096 *:9443 *:* users:((\"server\",pid=42,fd=3))"
TURN_TCP = "LISTEN 0 1024 10.0.0.10:3478 0.0.0.0:* users:((\"turnserver\",pid=43,fd=3))"
TURN_UDP = "UNCONN 0 0 10.0.0.10:3478 0.0.0.0:* users:((\"turnserver\",pid=43,fd=4))"
RELAY_SOCKET = "UNCONN 0 0 10.0.0.10:{port} 0.0.0.0:* users:((\"{process}\",pid={pid},fd=9))"
# Each simulated pfctl or dnctl call starts a Python interpreter, about 25 of them
# before PF is enabled, so a loaded machine takes seconds. Wait on the simulation's
# result with a generous upper bound instead of assuming how fast it runs.
SIMULATED_PF_LIMIT = 60


class WeakNetworkTest(unittest.TestCase):
    def setUp(self):
        (REPO / ".cache").mkdir(exist_ok=True)

    def test_shell_syntax_and_shellcheck(self):
        for command in (["bash", "-n"], ["shellcheck"]):
            result = subprocess.run(
                [*command, "scripts/weak-network.sh"], cwd=REPO, capture_output=True, text=True, timeout=5,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_help_warns_against_other_pf_tools_during_a_session(self):
        result = subprocess.run(
            ["bash", "scripts/weak-network.sh", "--help"], cwd=REPO, capture_output=True, text=True, timeout=5,
        )
        self.assertIn("运行期间不要开启其他依赖 PF 的工具", result.stderr)

    def test_presets_use_scoped_udp_rules(self):
        for preset, bandwidth, delay, loss in (
            ("lan-wifi", "0", "0", "0.02"),
            ("wan-good", "20Mbit/s", "20", "0.005"),
            ("wan-fair", "8Mbit/s", "50", "0.02"),
            ("wan-poor", "4Mbit/s", "75", "0.03"),
        ):
            with self.subTest(preset=preset):
                result = subprocess.run(
                    ["bash", "scripts/weak-network.sh", "--dry-run", preset, "192.0.2.1", "192.0.2.2"],
                    cwd=REPO, capture_output=True, text=True, timeout=5,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                rules = [line for line in result.stdout.splitlines() if line.startswith("dummynet ")]
                self.assertTrue(any("out quick inet proto udp from 192.0.2.1 to 192.0.2.2" in line for line in rules))
                self.assertTrue(any("in quick inet proto udp from 192.0.2.2 to 192.0.2.1" in line for line in rules))
                self.assertTrue(all("proto udp" in line and " any " not in line for line in rules))
                self.assertIn(f"bw {bandwidth} delay {delay} plr {loss}", result.stdout)
                if preset == "lan-wifi":
                    self.assertIn("probability 20%", result.stdout)
                    self.assertIn("delay 25 plr 0.02", result.stdout)
                if sys.platform == "darwin":
                    parsed = subprocess.run(
                        ["/sbin/pfctl", "-n", "-a", "com.apple/mac-desktop-weak-network", "-f", "-"],
                        input="\n".join(rules) + "\n", capture_output=True, text=True, timeout=5,
                    )
                    self.assertEqual(parsed.returncode, 0, parsed.stderr)

    def test_rejects_address_expressions_and_mixed_families(self):
        for peer in ("any", "192.0.2.0/24", "192.0.2.2\nblock all", "fd00::2"):
            result = subprocess.run(
                ["bash", "scripts/weak-network.sh", "--dry-run", "wan-good", "192.0.2.1", peer],
                cwd=REPO, capture_output=True, text=True, timeout=5,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("dummynet", result.stdout)

    def simulated_session(self, root, stop, pf_profile="disabled-clean"):
        def fixture_path(name):
            return shlex.quote(str(root / name))

        script = root / "weak-network.sh"
        source = (REPO / "scripts/weak-network.sh").read_text()
        script.write_text(source.replace("/var/run/mac-desktop-weak-network", fixture_path("state"))
                          .replace("/sbin/pfctl", fixture_path("pfctl"))
                          .replace("/usr/sbin/dnctl", fixture_path("dnctl"))
                          .replace("(( EUID == 0 ))", "true"))
        shim = root / "shim"
        shim.write_text(f"#!{sys.executable}\n" + WEAK_NETWORK_COMMANDS)
        shim.chmod(0o755)
        for command in ("pfctl", "dnctl"):
            (root / command).symlink_to(shim)
        return ["bash", str(script)], {
            **os.environ, "TEST_ROOT": str(root), "TEST_STOP": stop, "TEST_PF_PROFILE": pf_profile,
        }

    @contextmanager
    def run_simulated_session(self, command, env):
        with subprocess.Popen(
            [*command, "wan-fair", "192.0.2.1", "192.0.2.2"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True,
        ) as process:
            try:
                yield process
            finally:
                if process.poll() is None:
                    with suppress(ProcessLookupError):
                        os.killpg(process.pid, signal.SIGKILL)
                    process.wait(timeout=5)

    def wait_for_pf_marker(self, root, marker, process):
        deadline = time.monotonic() + SIMULATED_PF_LIMIT
        while not (root / marker).exists() and process.poll() is None and time.monotonic() < deadline:
            time.sleep(0.02)
        if not (root / marker).exists():
            exited = "" if process.poll() is None else f", exited {process.returncode}: {process.stderr.read()}"
            self.fail(f"mock PF did not reach {marker}{exited}")

    def restore_session(self, command, env, root):
        restored = subprocess.run([*command, "--restore"], env=env, capture_output=True, text=True,
                                  timeout=SIMULATED_PF_LIMIT)
        self.assertEqual(restored.returncode, 0, restored.stderr)
        for path in ("state", "loaded", "pf-enabled", "42870", "42871"):
            self.assertFalse((root / path).exists(), path)

    def restore_abandoned_session_twice(self, command, env, root):
        self.restore_session(command, env, root)
        self.restore_session(command, env, root)

    def start_and_restore_session(self, command, env, root):
        with self.run_simulated_session(command, env) as process:
            self.wait_for_pf_marker(root, "pf-enabled", process)
            self.restore_session(command, env, root)
            output, errors = process.communicate(timeout=SIMULATED_PF_LIMIT)
            self.assertEqual(process.returncode, 0, errors)
            self.assertIn("wan-fair active for UDP", output)

    def test_recovers_an_abandoned_directory_before_any_setup(self):
        with tempfile.TemporaryDirectory(dir=REPO / ".cache") as temporary:
            root = Path(temporary)
            command, env = self.simulated_session(root, "empty")
            (root / "state").mkdir()
            restored = subprocess.run([*command, "--restore"], env=env, capture_output=True, text=True,
                                      timeout=SIMULATED_PF_LIMIT)
            self.assertEqual(restored.returncode, 0, restored.stderr)
            self.assertFalse((root / "state").exists())
            self.assertFalse((root / "calls").exists())

    def test_restores_after_sigkill_during_anchor_load_or_pf_enable(self):
        markers = {"during-load": "partial-anchor", "before-enable": "loaded", "after-enable": "pf-enabled"}
        for stop, marker in markers.items():
            with self.subTest(stop=stop), tempfile.TemporaryDirectory(dir=REPO / ".cache") as temporary:
                root = Path(temporary)
                command, env = self.simulated_session(root, stop)
                with self.run_simulated_session(command, env) as process:
                    self.wait_for_pf_marker(root, marker, process)
                    self.assertTrue((root / "state" / "we-enabled-pf").is_file())
                    os.killpg(process.pid, signal.SIGKILL)
                    self.assertEqual(process.wait(timeout=5), -signal.SIGKILL)

                self.restore_abandoned_session_twice(command, env, root)
                calls = (root / "calls").read_text().splitlines()
                self.assertEqual(calls.count("pfctl -e"), int(stop == "after-enable"))
                self.assertEqual(calls.count("pfctl -d"), 1)
                if stop == "during-load":
                    self.start_and_restore_session(command, {**env, "TEST_STOP": "restore"}, root)
                    relaunch_calls = (root / "calls").read_text().splitlines()[len(calls):]
                    self.assertEqual(relaunch_calls.count("pfctl -e"), 1)
                    self.assertEqual(relaunch_calls.count("pfctl -d"), 1)
                    self.assertFalse((root / "partial-anchor").exists())

    def test_retries_restore_after_real_pf_disable_error(self):
        with tempfile.TemporaryDirectory(dir=REPO / ".cache") as temporary:
            root = Path(temporary)
            command, env = self.simulated_session(root, "disable-error")
            state = root / "state"
            state.mkdir()
            (state / "we-enabled-pf").touch()
            (root / "pf-enabled").touch()
            restored = subprocess.run([*command, "--restore"], env=env, capture_output=True, text=True,
                                      timeout=SIMULATED_PF_LIMIT)
            self.assertNotEqual(restored.returncode, 0)
            self.assertIn("DIOCSTOP: Input/output error", restored.stderr)
            self.assertTrue((state / "we-enabled-pf").is_file())
            self.assertTrue((root / "pf-enabled").is_file())
            restored = subprocess.run([*command, "--restore"], env={**env, "TEST_STOP": "restore"},
                                      capture_output=True, text=True, timeout=SIMULATED_PF_LIMIT)
            self.assertEqual(restored.returncode, 0, restored.stderr)
            self.assertFalse(state.exists())
            self.assertFalse((root / "pf-enabled").exists())

    def test_rejects_unsafe_pf_setup_before_network_changes(self):
        dormant_rules = "PF 当前停用且已载有其他规则，启用会影响整机网络，已取消"
        for profile, error in (
            ("enabled", "PF is already enabled"),
            ("unknown-status", "Cannot determine whether PF is enabled"),
            ("root-filter", dormant_rules),
            ("nested-nat", dormant_rules),
            ("nested-dummynet", dormant_rules),
            ("nested-query-error", "DIOCGETRULES"),
            ("dormant-state", "PF is disabled and has existing states"),
            ("occupied-anchor", "The weak-network PF anchor is already in use"),
        ):
            with self.subTest(profile=profile), tempfile.TemporaryDirectory(dir=REPO / ".cache") as temporary:
                root = Path(temporary)
                command, env = self.simulated_session(root, "load-error", pf_profile=profile)
                result = subprocess.run(
                    [*command, "wan-fair", "192.0.2.1", "192.0.2.2"], env=env,
                    capture_output=True, text=True, timeout=SIMULATED_PF_LIMIT,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue((root / "calls").exists(), result.stderr)
                calls = (root / "calls").read_text().splitlines()
                self.assertTrue(all(call.startswith("pfctl ") and " -s " in call for call in calls), calls)
                self.assertIn(error, result.stderr)
                if profile == "occupied-anchor":
                    anchor_query = "pfctl -a com.apple/mac-desktop-weak-network -s "
                    self.assertFalse(any(call.startswith(anchor_query) for call in calls), calls)
                self.assertFalse((root / "state").exists())

    def test_starts_with_pf_disabled_before_its_first_enable(self):
        with tempfile.TemporaryDirectory(dir=REPO / ".cache") as temporary:
            root = Path(temporary)
            command, env = self.simulated_session(root, "restore", pf_profile="disabled-never-enabled")
            self.start_and_restore_session(command, env, root)
            calls = (root / "calls").read_text().splitlines()
            self.assertEqual(calls.count("pfctl -e"), 1)
            self.assertEqual(calls.count("pfctl -d"), 1)

    def test_restores_only_its_rules_pipes_and_pf_state(self):
        for stop in ("interrupt", "restore", "load-error", "enable-interrupt", "killed"):
            with self.subTest(stop=stop), tempfile.TemporaryDirectory(
                dir=REPO / ".cache", prefix="weak network $state ",
            ) as temporary:
                root = Path(temporary)
                command, env = self.simulated_session(root, stop)
                with self.run_simulated_session(command, env) as process:
                    if stop != "load-error":
                        marker = "enabling" if stop == "enable-interrupt" else "pf-enabled"
                        self.wait_for_pf_marker(root, marker, process)
                        if stop in ("interrupt", "enable-interrupt"):
                            os.killpg(process.pid, signal.SIGINT)
                        elif stop == "killed":
                            os.killpg(process.pid, signal.SIGKILL)
                            process.wait(timeout=5)
                            self.restore_abandoned_session_twice(command, env, root)
                        else:
                            self.restore_session(command, env, root)
                    _, errors = process.communicate(timeout=SIMULATED_PF_LIMIT)
                    expected_exit = {"interrupt": 130, "restore": 0, "load-error": 1,
                                     "enable-interrupt": 130, "killed": -signal.SIGKILL}
                    self.assertEqual(process.returncode, expected_exit[stop], errors)
                self.assertFalse((root / "state").exists())
                clear_anchor = "pfctl -a com.apple/mac-desktop-weak-network -f /dev/null\n"
                calls = (root / "calls").read_text()
                self.assertFalse((root / "pf-enabled").exists())
                self.assertEqual(calls.count("pfctl -e\n"), 0 if stop == "load-error" else 1)
                self.assertEqual(calls.count("pfctl -d\n"), 1)
                self.assertEqual(calls.count(clear_anchor), 1)
                self.assertEqual(calls.count("dnctl pipe delete 42870\n"), 1)
                self.assertEqual(calls.count("dnctl pipe delete 42871\n"), 1)
                self.assertTrue(calls.endswith(
                    clear_anchor +
                    "dnctl pipe show 42870\n"
                    "dnctl pipe delete 42870\n"
                    "dnctl pipe show 42871\n"
                    "dnctl pipe delete 42871\n"
                    "pfctl -d\n"
                ))



WEAK_NETWORK_COMMANDS = """
import os
import re
from pathlib import Path
import sys
import time

root = Path(os.environ["TEST_ROOT"])
name = Path(sys.argv[0]).name
args = sys.argv[1:]
if name == "pfctl" and args[:1] == ["-q"]:
    args.pop(0)
with (root / "calls").open("a") as log:
    print(name, *args, file=log)
if name == "pfctl":
    pf_enabled = root / "pf-enabled"
    profile = os.environ["TEST_PF_PROFILE"]
    if args == ["-s", "info"]:
        status = {
            "enabled": "Status: Enabled for 0 days 01:00:00           Debug: Urgent",
            "disabled-clean": "Status: Disabled for 0 days 00:01:00",
            "disabled-never-enabled": "Status: Disabled                              Debug: Urgent",
            "unknown-status": "Status: DisabledUnknown                        Debug: Urgent",
        }
        print("Status: Enabled" if pf_enabled.exists() else status.get(profile, "Status: Disabled"))
    elif args == ["-s", "rules"]:
        print('scrub-anchor "com.apple/*" all fragment reassemble')
        print('anchor "com.apple/*" all')
        if profile == "root-filter":
            print("block drop all")
    elif args == ["-s", "nat"]:
        print('nat-anchor "com.apple/*" all')
        print('rdr-anchor "com.apple/*" all')
    elif args == ["-s", "dummynet"]:
        print('dummynet-anchor "com.apple/*"')
    elif args == ["-s", "states"] and profile == "dormant-state":
        print("all udp 192.0.2.10:12345 -> 198.51.100.2:3478 MULTIPLE:MULTIPLE")
    elif args == ["-v", "-s", "Anchors"]:
        for ruleset in ("com.apple", "com.apple/lab", "com.apple/lab/nested"):
            print(" ", ruleset)
        if profile == "occupied-anchor" or (root / "partial-anchor").exists():
            print("  com.apple/mac-desktop-weak-network")
    elif args[:2] == ["-a", "com.apple"] and args[2:] == ["-s", "rules"]:
        print('anchor "200.AirDrop/*" all')
    elif args[:2] == ["-a", "com.apple/lab/nested"] and args[2:3] == ["-s"]:
        if profile == "nested-nat" and args[3] == "nat":
            print("nat on en0 inet from 192.0.2.0/24 to any -> 198.51.100.5")
        if profile == "nested-dummynet" and args[3] == "dummynet":
            print("dummynet out all pipe 1")
        if profile == "nested-query-error" and args[3] == "rules":
            print("pfctl: DIOCGETRULES: Input/output error", file=sys.stderr)
    elif args == ["-e"]:
        assert (root / "state" / "we-enabled-pf").exists()
        assert (root / "loaded").exists()
        pf_enabled.touch()
        stop = os.environ["TEST_STOP"]
        if stop == "enable-interrupt":
            (root / "enabling").touch()
            time.sleep(0.5)
        if stop == "after-enable":
            time.sleep(10)
    elif args == ["-d"]:
        if os.environ["TEST_STOP"] == "disable-error":
            print("pfctl: DIOCSTOP: Input/output error", file=sys.stderr)
            sys.exit(1)
        if not pf_enabled.exists():
            print("pfctl: pf not enabled", file=sys.stderr)
            sys.exit(1)
        pf_enabled.unlink()
    elif "-f" in args and "-n" not in args:
        assert args[:2] == ["-a", "com.apple/mac-desktop-weak-network"]
        if args[-1] == "/dev/null":
            (root / "partial-anchor").unlink(missing_ok=True)
            (root / "loaded").unlink(missing_ok=True)
            sys.exit(0)
        if os.environ["TEST_STOP"] == "load-error":
            sys.exit(1)
        if os.environ["TEST_STOP"] == "during-load":
            (root / "partial-anchor").touch()
            time.sleep(10)
        (root / "loaded").touch()
        if os.environ["TEST_STOP"] == "before-enable":
            time.sleep(10)
elif args[2] == "config":
    (root / args[1]).touch()
elif args[1] == "show":
    if (root / args[2]).exists():
        print(args[2] + ":")
elif args[1] == "delete":
    (root / args[2]).unlink()
"""


class DeploymentTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.deploy = self.root / "deploy"
        self.commands = self.root / "bin"
        self.config = self.root / "etc/mac-desktop"
        self.units = self.root / "etc/systemd/system"
        self.trust = self.root / "etc/pki/tls/certs/ca-bundle.crt"
        self.tmpfiles = self.root / "etc/tmpfiles.d"
        self.turn_logs = self.root / "var/log/mac-desktop-turn"
        for directory in (self.deploy, self.commands, self.config, self.units, self.trust.parent, self.tmpfiles):
            directory.mkdir(parents=True)
        self.trust.touch()
        self.acme = self.config / "acme.env"
        self.acme.write_text("ACME_EMAIL=owner@example.test\nACME_DNS_PROVIDER=route53\n"
                             "AWS_REGION=ap-northeast-2\nAWS_HOSTED_ZONE_ID=Z0123456789\n")
        self.state = self.root / "var/lib/mac-desktop"
        self.backups = self.root / "var/backups/mac-desktop"
        self.cache = self.root / "var/cache/mac-desktop"
        self.installed = self.root / "usr/local/lib/mac-desktop"
        for source in (REPO / "deploy").iterdir():
            body = source.read_text()
            for path in ("/etc/mac-desktop", "/etc/systemd/system", "/usr/local/lib/mac-desktop",
                         "/etc/pki/tls/certs/ca-bundle.crt", "/var/lib/mac-desktop",
                         "/var/backups/mac-desktop", "/var/cache/mac-desktop",
                         "/etc/tmpfiles.d", "/var/log/mac-desktop-turn"):
                body = body.replace(path, str(self.root) + path)
            (self.deploy / source.name).write_text(body)
        self.inputs = self.root / "inputs"
        self.inputs.mkdir()
        for binary in ("server", "turnserver", "lego"):
            (self.inputs / binary).write_text(binary)
            (self.inputs / binary).chmod(0o755)
        inputs = (self.deploy / "env.example").read_text()
        inputs = inputs.replace("TURN_SHARED_SECRET=\n", f"TURN_SHARED_SECRET={'1' * 64}\n")
        (self.inputs / "deploy.env").write_text(inputs)
        self.deploy_env_template = inputs

        # Advance the script's existing readiness deadline without sleeping.
        bash_env = self.root / "bash-env"
        bash_env.write_text("sleep() { SECONDS=$((SECONDS + 30)); }\n")
        self.environment = {
            **os.environ, "PATH": f"{self.commands}:{os.environ['PATH']}",
            "BASH_ENV": str(bash_env), "TEST_ROOT": str(self.root),
            "TEST_GO_READY": "1",
            "TEST_TURN_TLS_READY": "1",
            "TEST_PRIVATE_IP": "10.0.0.10", "TEST_TURN_TCP": TURN_TCP, "TEST_TURN_UDP": TURN_UDP,
        }
        shim = self.commands / "shim"
        shim.write_text(f"#!{sys.executable}\n" + COMMANDS)
        shim.chmod(0o755)
        for command in ("uname", "id", "stat", "flock", "ss", "systemctl", "getent", "install",
                        "mv", "chgrp", "ip", "curl", "journalctl", "timeout", "openssl", "sha256sum", "dnf",
                        "systemd-tmpfiles"):
            (self.commands / command).symlink_to(shim)

    def install(self, **environment):
        return subprocess.run(
            ["bash", str(self.deploy / "install.sh"),
             *(str(self.inputs / name) for name in ("server", "turnserver", "lego", "deploy.env"))],
            env={**self.environment, **environment}, capture_output=True, text=True, timeout=30,
        )

    def install_bundle(self, *arguments, **environment):
        return subprocess.run(
            ["bash", str(self.deploy / "install.sh"), *arguments],
            env={**self.environment, **environment}, capture_output=True, text=True, timeout=30,
        )

    def make_bundle(self, server="server from bundle"):
        binary = self.deploy / "bin/mac-desktop-server"
        binary.parent.mkdir(exist_ok=True)
        binary.write_text(server)
        binary.chmod(0o755)

    def cache_dependencies(self):
        for path in ("coturn-4.19.2/bin/turnserver", "lego-v5.7.0/lego"):
            binary = self.cache / path
            binary.parent.mkdir(parents=True)
            binary.write_text("cached " + binary.name)
            binary.chmod(0o755)

    def systemctl_calls(self):
        log = self.root / "systemctl.log"
        return log.read_text().splitlines() if log.exists() else []

    def backup_archives(self):
        return sorted(self.backups.glob("mac-desktop-*.tar.gz")) if self.backups.exists() else []

    def set_deploy_env(self, *lines):
        """Write the test's deploy.env with these lines after the example's settings."""
        (self.inputs / "deploy.env").write_text(self.deploy_env_template + "".join(line + "\n" for line in lines))

    def server_env(self):
        return dict(line.split("=", 1) for line in (self.config / "server.env").read_text().splitlines())

    def assert_upgrade_refused(self, result, message):
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(message, result.stderr)
        self.assertEqual(self.backup_archives(), [])
        self.assertFalse((self.installed / ".upgrade-in-progress").exists())
        self.assertFalse(any(call.split()[0] in ("restart", "stop", "start", "enable", "daemon-reload")
                             for call in self.systemctl_calls()))

    def test_first_install_creates_no_backup(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.backup_archives(), [])
        self.assertEqual((self.installed / "server").read_text(), "server")
        self.assertIn("as admin with the initial password 123qwe and change it", result.stderr)

    def test_upgrade_keeps_data_and_backs_up_the_previous_install(self):
        self.assertEqual(self.install().returncode, 0)
        self.state.mkdir(parents=True)
        (self.state / "devices.json").write_text('{"devices": ["mac-mini"]}')
        # The admin console's event log (DKS-513) lives in the data directory too.
        (self.state / "events").mkdir(mode=0o700)
        (self.state / "events/2026-11-30.jsonl").write_text('{"type": "device.online"}\n')
        (self.inputs / "server").write_text("new server")

        (self.state / "accounts.json").write_text('{"admin": {"passwordHash": "x"}, "accounts": []}')
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("initial password 123qwe", result.stderr)
        self.assertEqual((self.state / "devices.json").read_text(), '{"devices": ["mac-mini"]}')
        self.assertEqual((self.installed / "server").read_text(), "new server")
        [archive] = self.backup_archives()
        self.assertIn(f"backed up the current installation to {archive}", result.stderr)
        with tarfile.open(archive) as backup:
            names = {name.lstrip("/") for name in backup.getnames()}
            self.assertIn(str(self.state / "devices.json").lstrip("/"), names)
            self.assertIn(str(self.state / "events/2026-11-30.jsonl").lstrip("/"), names)
            self.assertIn(str(self.config / "server.env").lstrip("/"), names)
            self.assertIn(str(self.installed / "server").lstrip("/"), names)
            self.assertIn(str(self.units / "mac-desktop.service").lstrip("/"), names)
            old_server = next(m for m in backup.getmembers() if m.name.endswith("mac-desktop/server"))
            self.assertEqual(backup.extractfile(old_server).read(), b"server")

    def test_install_removes_the_unused_owner_setup_code(self):
        # The Go service wrote the owner setup code before the admin opened accounts (ADR 0005); nothing
        # reads it any more (DKS-647). It goes on the first install and on every upgrade.
        self.state.mkdir(parents=True)
        setup_code = self.state / "owner-setup-code"
        setup_code.write_text("ABCD-EFGH-JKLM\n")
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(setup_code.exists())

        (self.state / "devices.json").write_text('{"devices": ["mac-mini"]}')
        setup_code.write_text("ABCD-EFGH-JKLM\n")
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(setup_code.exists())
        self.assertEqual((self.state / "devices.json").read_text(), '{"devices": ["mac-mini"]}')

    def test_keeps_the_five_most_recent_backups(self):
        created = []
        for _ in range(8):
            result = self.install()
            self.assertEqual(result.returncode, 0, result.stderr)
            created += [line.rsplit(" ", 1)[1] for line in result.stderr.splitlines()
                        if "backed up the current installation to" in line]
        self.assertEqual(len(created), 7)
        self.assertEqual([str(a) for a in self.backup_archives()], created[-5:])

    def test_rollback_restores_the_most_recent_backup(self):
        tls = self.config / "tls"
        (tls / "version.old").mkdir(parents=True)
        (tls / "version.old/privkey.pem").write_text("old key")
        (tls / "current").symlink_to("version.old")
        self.assertEqual(self.install().returncode, 0)
        (self.inputs / "server").write_text("server 2")
        self.assertEqual(self.install().returncode, 0)
        self.state.mkdir(parents=True)
        (self.state / "devices.json").write_text("devices at server 2")
        (self.state / "events").mkdir()
        (self.state / "events/2026-11-30.jsonl").write_text("events at server 2\n")
        (self.inputs / "server").write_text("broken server 3")
        self.assertEqual(self.install().returncode, 0)
        # A renewal after the last backup switched the certificate.
        (tls / "version.new").mkdir()
        (tls / "current").unlink()
        (tls / "current").symlink_to("version.new")
        (self.state / "devices.json").write_text("devices at server 3")
        (self.state / "events/2026-11-30.jsonl").write_text("events at server 2\nevents at server 3\n")
        (self.state / "events/2026-12-01.jsonl").write_text("events after the backup\n")

        result = self.install_bundle("--rollback", TEST_TURN_ACTIVE="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.installed / "server").read_text(), "server 2")
        self.assertEqual((self.state / "devices.json").read_text(), "devices at server 2")
        # The event log goes back with the data directory; days that began after the backup stay.
        self.assertEqual((self.state / "events/2026-11-30.jsonl").read_text(), "events at server 2\n")
        self.assertEqual((self.state / "events/2026-12-01.jsonl").read_text(), "events after the backup\n")
        self.assertEqual(os.readlink(tls / "current"), "version.old")
        self.assertFalse((tls / "version.new").exists())
        self.assertFalse((self.installed / ".upgrade-in-progress").exists())
        [snapshot] = self.backups.glob("pre-rollback-*.tar.gz")
        with tarfile.open(snapshot) as replaced:
            server = next(m for m in replaced.getmembers() if m.name.endswith("lib/mac-desktop/server"))
            self.assertEqual(replaced.extractfile(server).read(), b"broken server 3")
        calls = self.systemctl_calls()
        self.assertIn("stop mac-desktop-turn-log.timer mac-desktop-turn-log.service mac-desktop-certificate.timer "
                      "mac-desktop-certificate.service mac-desktop.service mac-desktop-turn.service", calls)
        self.assertIn("enable --now mac-desktop.service mac-desktop-turn.service "
                      "mac-desktop-certificate.timer mac-desktop-turn-log.timer", calls)
        self.assertEqual(calls[-1], "is-active --quiet mac-desktop-turn.service")

    def test_rollback_can_restore_the_state_it_replaced(self):
        def rollback(*arguments):
            return subprocess.run(
                ["bash", str(self.installed / "install.sh"), "--rollback", *arguments],
                env={**self.environment, "TEST_TURN_ACTIVE": "1"},
                capture_output=True, text=True, timeout=30,
            )

        self.assertEqual(self.install().returncode, 0)
        (self.installed / "install.sh").write_text("echo old installer >&2\nexit 75\n")
        self.state.mkdir(parents=True)
        for name in ("accounts.json", "devices.json"):
            (self.state / name).write_text(f"{name} before upgrade")
        (self.inputs / "server").write_text("server before rollback")
        self.assertEqual(self.install().returncode, 0)
        for name in ("accounts.json", "devices.json"):
            (self.state / name).write_text(f"{name} before rollback")
        with Path(self.environment["BASH_ENV"]).open("a") as env:
            env.write("date() { printf '%s\\n' 20261227T012240Z; }\n")

        result = rollback()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.installed / "server").read_text(), "server")
        [snapshot] = self.backups.glob("pre-rollback*.tar.gz")
        self.assertIn(f"the replaced state is in {snapshot}", result.stderr)
        original_snapshot = snapshot.read_bytes()

        result = rollback(str(snapshot))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.installed / "server").read_text(), "server before rollback")
        for name in ("accounts.json", "devices.json"):
            self.assertEqual((self.state / name).read_text(), f"{name} before rollback")
        self.assertEqual(snapshot.read_bytes(), original_snapshot)
        snapshots = sorted(self.backups.glob("pre-rollback-20261227T012240Z-*.tar.gz"))
        self.assertEqual(len(snapshots), 2)
        self.assertIn(f"the replaced state is in {snapshots[-1]}", result.stderr)
        with tarfile.open(snapshots[-1]) as replaced:
            self.assertEqual(replaced.extractfile(str(self.installed / "server")).read(), b"server")

    def test_rollback_rotates_only_its_snapshots_and_keeps_the_restore_source(self):
        self.assertEqual(self.install().returncode, 0)
        (self.inputs / "server").write_text("upgraded server")
        self.assertEqual(self.install().returncode, 0)
        [upgrade_backup] = self.backup_archives()
        backup_contents = upgrade_backup.read_bytes()
        legacy = self.backups / "pre-rollback.tar.gz"
        legacy.write_bytes(backup_contents)
        stamp = "20261227T012240Z"
        with Path(self.environment["BASH_ENV"]).open("a") as env:
            env.write(f"date() {{ printf '%s\\n' {stamp}; }}\n")
        snapshots = [self.backups / f"pre-rollback-{stamp}-{n:06d}.tar.gz" for n in range(8)]
        for snapshot in snapshots[:5]:
            snapshot.write_bytes(backup_contents)
        source_alias = self.root / "backup to restore.tar.gz"
        source_alias.symlink_to(snapshots[0])

        result = self.install_bundle("--rollback", str(source_alias), TEST_TURN_ACTIVE="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.installed / "server").read_text(), "server")
        self.assertEqual(snapshots[0].read_bytes(), backup_contents)
        self.assertEqual(sorted(self.backups.glob("pre-rollback-*.tar.gz")),
                         [snapshots[0], *snapshots[2:6]])

        for _ in range(2):
            result = self.install_bundle("--rollback", TEST_TURN_ACTIVE="1")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"restored {upgrade_backup} (", result.stderr)
        self.assertEqual(sorted(self.backups.glob("pre-rollback-*.tar.gz")), snapshots[3:])
        self.assertEqual(upgrade_backup.read_bytes(), backup_contents)
        self.assertEqual(legacy.read_bytes(), backup_contents)

        upgrade_backup.unlink()
        result = self.install_bundle("--rollback", TEST_TURN_ACTIVE="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no backup to restore", result.stderr)

    def test_rollback_can_restore_a_readable_archive_left_by_an_interrupted_write(self):
        self.installed.mkdir(parents=True)
        server = self.installed / "server"
        server.write_text("server in interrupted snapshot")
        self.backups.mkdir(parents=True)
        archive = self.backups / "pre-rollback-20261227T012240Z-000000.tar.gz.partial"
        subprocess.run(["tar", "-czPf", str(archive), str(server)], check=True)
        original = archive.read_bytes()
        server.write_text("server before rollback")
        with Path(self.environment["BASH_ENV"]).open("a") as env:
            env.write("date() { printf '%s\\n' 20261227T012240Z; }\n")

        result = self.install_bundle("--rollback", str(archive), TEST_TURN_ACTIVE="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(server.read_text(), "server in interrupted snapshot")
        self.assertEqual(archive.read_bytes(), original)

    def test_retrying_a_failed_upgrade_keeps_the_last_good_backup(self):
        self.assertEqual(self.install().returncode, 0)
        (self.inputs / "server").write_text("broken server")
        failed = self.install(TEST_GO_READY="0")
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn(f"sudo bash {self.installed}/install.sh --rollback", failed.stderr)
        retried = self.install(TEST_GO_READY="0")
        self.assertNotEqual(retried.returncode, 0)
        self.assertIn("the previous install did not finish; keeping the existing backups", retried.stderr)
        self.assertEqual(len(self.backup_archives()), 1)

        result = self.install_bundle("--rollback", TEST_TURN_ACTIVE="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.installed / "server").read_text(), "server")
        # The next upgrade after the rollback backs up again.
        self.assertEqual(self.install().returncode, 0)
        self.assertEqual(len(self.backup_archives()), 2)

    def test_rollback_refuses_an_unreadable_backup_before_stopping_services(self):
        self.assertEqual(self.install().returncode, 0)
        self.assertEqual(self.install().returncode, 0)
        (self.root / "systemctl.log").unlink()
        broken = self.backups / "mac-desktop-99991231T235959Z-00.tar.gz"
        broken.write_bytes(b"truncated")
        result = self.install_bundle("--rollback", TEST_TURN_ACTIVE="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not a readable backup; nothing was changed", result.stderr)
        self.assertEqual(self.systemctl_calls(), [])

    def test_failed_backup_stops_the_upgrade_before_any_change(self):
        self.assertEqual(self.install().returncode, 0)
        (self.root / "systemctl.log").unlink()
        failing = self.root / "failing-tar"
        failing.mkdir()
        (failing / "tar").write_text("#!/bin/sh\nexit 2\n")
        (failing / "tar").chmod(0o755)
        (self.inputs / "server").write_text("new server")
        result = self.install(PATH=f"{failing}:{self.environment['PATH']}")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("could not back up the current installation", result.stderr)
        self.assertEqual(list(self.backups.iterdir()), [])
        self.assertEqual((self.installed / "server").read_text(), "server")
        self.assertFalse((self.installed / ".upgrade-in-progress").exists())
        self.assertFalse(any(call.split()[0] in ("restart", "stop", "start", "enable", "daemon-reload")
                             for call in self.systemctl_calls()))

    def test_rollback_without_backups_changes_nothing(self):
        result = self.install_bundle("--rollback")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no backup to restore", result.stderr)
        self.assertEqual(self.systemctl_calls(), [])

    def test_bundle_first_run_creates_config_and_stops_for_acme_settings(self):
        self.make_bundle()
        self.acme.unlink()
        result = self.install_bundle()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fill in ACME_EMAIL AWS_HOSTED_ZONE_ID", result.stderr)
        self.assertIn("run the same command again", result.stderr)

        settings = dict(line.split("=", 1) for line in (self.config / "deploy.env").read_text().splitlines()
                        if line and not line.startswith("#"))
        self.assertRegex(settings["TURN_SHARED_SECRET"], r"^[0-9a-f]{64}$")
        self.assertEqual(settings["TURN_REALM"], "desktop.dkeepersun.com")
        self.assertIn("ACME_EMAIL=\n", self.acme.read_text())
        self.assertFalse((self.config / "server.env").exists())
        self.assertEqual(self.systemctl_calls(), [])

        # The second run keeps the generated secrets and the edited ACME settings.
        generated = (self.config / "deploy.env").read_text()
        self.acme.write_text("ACME_EMAIL=owner@example.test\nACME_DNS_PROVIDER=route53\n"
                             "AWS_HOSTED_ZONE_ID=Z0123456789\n")
        self.cache_dependencies()
        result = self.install_bundle()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.config / "deploy.env").read_text(), generated)
        self.assertEqual((self.installed / "server").read_text(), "server from bundle")
        self.assertEqual((self.installed / "turnserver").read_text(), "cached turnserver")
        self.assertEqual((self.installed / "lego").read_text(), "cached lego")
        self.assertTrue((self.installed / "install.sh").exists())
        self.assertFalse((self.installed / ".upgrade-in-progress").exists())
        server_env = (self.config / "server.env").read_text()
        self.assertIn(f"TURN_SHARED_SECRET={settings['TURN_SHARED_SECRET']}\n", server_env)

    def test_bundle_rejects_unchecked_dependency_download(self):
        self.make_bundle()
        (self.inputs / "deploy.env").replace(self.config / "deploy.env")
        result = self.install_bundle()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("checksum mismatch", result.stderr)
        self.assertIn("could not prepare coturn and lego", result.stderr)
        self.assertFalse((self.cache / "lego-v5.7.0/lego").exists())
        self.assertFalse((self.root / "dnf.log").exists())
        self.assertFalse((self.config / "server.env").exists())
        self.assertEqual(self.systemctl_calls(), ["show --property=MainPID --value mac-desktop.service",
                                                  "show --property=MainPID --value mac-desktop-turn.service"])

    def test_bundle_without_go_binary_points_to_the_server_package(self):
        result = self.install_bundle()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("MacDesktop-Server-<version>-linux-<arch>.tar.gz", result.stderr)
        self.assertFalse((self.config / "deploy.env").exists())

    def curl_downloads(self):
        log = self.root / "curl.log"
        return log.read_text().splitlines() if log.exists() else []

    def test_bundle_downloads_lego_for_the_machine_architecture(self):
        self.make_bundle()
        (self.inputs / "deploy.env").replace(self.config / "deploy.env")
        for machine, asset in (("x86_64", "lego_v5.7.0_linux_amd64.tar.gz"),
                               ("aarch64", "lego_v5.7.0_linux_arm64.tar.gz")):
            with self.subTest(machine=machine):
                (self.root / "curl.log").unlink(missing_ok=True)
                result = self.install_bundle(TEST_MACHINE=machine)
                # The simulated download never matches the pinned checksum.
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("checksum mismatch", result.stderr)
                self.assertEqual(self.curl_downloads(),
                                 [f"https://github.com/go-acme/lego/releases/download/v5.7.0/{asset}"])

    def test_bundle_refuses_an_unsupported_architecture_before_downloading(self):
        self.make_bundle()
        (self.inputs / "deploy.env").replace(self.config / "deploy.env")
        result = self.install_bundle(TEST_MACHINE="riscv64")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no pinned lego build for riscv64", result.stderr)
        self.assertEqual(self.curl_downloads(), [])
        self.assertFalse((self.config / "server.env").exists())

    def uninstall(self, **environment):
        return subprocess.run(
            ["bash", str(self.deploy / "uninstall.sh")],
            env={**self.environment, **environment}, capture_output=True, text=True, timeout=30,
        )

    def test_uninstall_removes_services_and_programs_but_keeps_configuration_and_data(self):
        self.assertEqual(self.install().returncode, 0)
        self.state.mkdir(parents=True)
        (self.state / "accounts.json").write_text('{"admin": {}}')
        server_env = (self.config / "server.env").read_text()
        (self.root / "systemctl.log").unlink()

        result = self.uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.systemctl_calls(), [
            "disable --now mac-desktop-certificate.timer",
            "stop mac-desktop-certificate.service",
            "disable --now mac-desktop-turn-log.timer",
            "stop mac-desktop-turn-log.service",
            "disable --now mac-desktop.service",
            "disable --now mac-desktop-turn.service",
            "daemon-reload",
        ])
        self.assertEqual(sorted(self.units.glob("mac-desktop*")), [])
        self.assertFalse(self.installed.exists())
        self.assertEqual((self.config / "server.env").read_text(), server_env)
        self.assertEqual((self.state / "accounts.json").read_text(), '{"admin": {}}')
        self.assertIn(f"kept {self.config}", result.stderr)
        self.assertIn(f"kept {self.state}", result.stderr)

        # Installing again picks up the kept configuration and data.
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.installed / "server").read_text(), "server")
        self.assertNotIn("initial password 123qwe", result.stderr)

    def test_uninstall_without_an_installation_changes_nothing(self):
        result = self.uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("nothing to uninstall", result.stderr)
        self.assertEqual(self.systemctl_calls(), [])

    def test_uninstall_requires_root_on_linux(self):
        self.assertEqual(self.install().returncode, 0)
        (self.root / "systemctl.log").unlink()
        result = self.uninstall(TEST_UID="501")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("uninstall requires root on Linux with systemd", result.stderr)
        self.assertEqual(self.systemctl_calls(), [])
        self.assertTrue((self.installed / "server").exists())

    def test_unsupported_key_in_the_env_file_is_refused_by_name_before_any_change(self):
        self.assertEqual(self.install().returncode, 0)
        before = (self.config / "server.env").read_text()
        # MAC_DESKTOP_ACCESS_KEY is the one a deploy.env from before DKS-266 still has (DKS-593).
        for key in ("MAC_DESKTOP_ACCESS_KEY", "MAC_DESKTOP_UNSUPPORTED_SETTING"):
            with self.subTest(key=key):
                (self.root / "systemctl.log").unlink(missing_ok=True)
                self.set_deploy_env(f"{key}={'0' * 64}")
                result = self.install()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"unsupported line for {key}", result.stderr)
                self.assertNotIn("0" * 64, result.stderr)
                self.assertEqual((self.config / "server.env").read_text(), before)
                self.assertEqual(self.systemctl_calls(), [])

    def test_minimum_versions_are_written_to_the_service_environment(self):
        self.set_deploy_env("MAC_DESKTOP_MIN_PROTOCOL_VERSION=1", "MAC_DESKTOP_MIN_APP_VERSION=0.2")
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        settings = self.server_env()
        self.assertEqual(settings["MAC_DESKTOP_MIN_PROTOCOL_VERSION"], "1")
        self.assertEqual(settings["MAC_DESKTOP_MIN_APP_VERSION"], "0.2")

    def test_raised_protocol_version_without_app_version_is_refused_before_any_change(self):
        self.assertEqual(self.install().returncode, 0)
        (self.root / "systemctl.log").unlink()
        installed = (self.config / "server.env").read_text()
        self.set_deploy_env("MAC_DESKTOP_MIN_PROTOCOL_VERSION=1")
        result = self.install()
        self.assert_upgrade_refused(result, "MAC_DESKTOP_MIN_APP_VERSION")
        self.assertIn("MAC_DESKTOP_MIN_PROTOCOL_VERSION=1", result.stderr)
        self.assertEqual((self.config / "server.env").read_text(), installed)

    def test_invalid_minimum_versions_are_refused_by_name(self):
        protocol, app = "MAC_DESKTOP_MIN_PROTOCOL_VERSION", "MAC_DESKTOP_MIN_APP_VERSION"
        cases = {
            "protocol not a number": (("one", "0.2"), protocol),
            "negative protocol": (("-1", "0.2"), protocol),
            "fractional protocol": (("1.5", "0.2"), protocol),
            "protocol beyond the Go service's integer range": (("9" * 20, "0.2"), protocol),
            "app version without a leading digit": (("1", "v0.2"), app),
            "app version with a comma": (("1", "0.2,0.3"), app),
            "app version longer than 32 characters": (("1", "1." * 16 + "0"), app),
        }
        for name, ((protocol_value, app_value), variable) in cases.items():
            with self.subTest(name):
                self.set_deploy_env(f"{protocol}={protocol_value}", f"{app}={app_value}")
                result = self.install()
                self.assert_upgrade_refused(result, variable)
                self.assertFalse((self.config / "server.env").exists())

    def test_app_version_is_not_checked_while_the_minimum_is_0(self):
        # Like the Go service, which reads the App version only for a minimum above 0.
        self.set_deploy_env("MAC_DESKTOP_MIN_PROTOCOL_VERSION=0", "MAC_DESKTOP_MIN_APP_VERSION=beta")
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_longest_valid_app_version_is_accepted(self):
        version = "1." * 15 + "10"
        self.assertEqual(len(version), 32)
        self.set_deploy_env("MAC_DESKTOP_MIN_PROTOCOL_VERSION=1", f"MAC_DESKTOP_MIN_APP_VERSION={version}")
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.server_env()["MAC_DESKTOP_MIN_APP_VERSION"], version)

    def test_upgrade_keeps_minimum_versions_the_env_file_does_not_set(self):
        self.assertEqual(self.install().returncode, 0)
        # The owner raised the minimum by editing server.env by hand, as before this script supported it.
        server_env = self.config / "server.env"
        server_env.write_text(server_env.read_text() +
                              "MAC_DESKTOP_MIN_PROTOCOL_VERSION=1\nMAC_DESKTOP_MIN_APP_VERSION=0.2\n")
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("keeping MAC_DESKTOP_MIN_PROTOCOL_VERSION=1", result.stderr)
        settings = self.server_env()
        self.assertEqual(settings["MAC_DESKTOP_MIN_PROTOCOL_VERSION"], "1")
        self.assertEqual(settings["MAC_DESKTOP_MIN_APP_VERSION"], "0.2")

        # A value in the env file wins, so writing 0 there lowers the minimum again.
        self.set_deploy_env("MAC_DESKTOP_MIN_PROTOCOL_VERSION=0")
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.server_env()["MAC_DESKTOP_MIN_PROTOCOL_VERSION"], "0")

    def test_env_file_minimum_is_not_mixed_with_the_kept_app_version(self):
        self.set_deploy_env("MAC_DESKTOP_MIN_PROTOCOL_VERSION=1", "MAC_DESKTOP_MIN_APP_VERSION=0.2")
        self.assertEqual(self.install().returncode, 0)
        (self.root / "systemctl.log").unlink()
        # Raising the protocol alone must not prompt people to upgrade to the App version for protocol 1.
        self.set_deploy_env("MAC_DESKTOP_MIN_PROTOCOL_VERSION=2")
        result = self.install()
        self.assert_upgrade_refused(result, "MAC_DESKTOP_MIN_APP_VERSION")
        self.assertEqual(self.server_env()["MAC_DESKTOP_MIN_PROTOCOL_VERSION"], "1")

    def test_env_file_app_version_alone_keeps_the_protocol_version(self):
        self.set_deploy_env("MAC_DESKTOP_MIN_PROTOCOL_VERSION=1", "MAC_DESKTOP_MIN_APP_VERSION=0.2")
        self.assertEqual(self.install().returncode, 0)
        self.set_deploy_env("MAC_DESKTOP_MIN_APP_VERSION=0.3")
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        settings = self.server_env()
        self.assertEqual(settings["MAC_DESKTOP_MIN_PROTOCOL_VERSION"], "1")
        self.assertEqual(settings["MAC_DESKTOP_MIN_APP_VERSION"], "0.3")

    def test_upgrade_keeps_an_indented_hand_edited_minimum(self):
        self.assertEqual(self.install().returncode, 0)
        server_env = self.config / "server.env"
        server_env.write_text(server_env.read_text() +
                              "  MAC_DESKTOP_MIN_PROTOCOL_VERSION=1\n\tMAC_DESKTOP_MIN_APP_VERSION=0.2\n")
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        settings = self.server_env()
        self.assertEqual(settings["MAC_DESKTOP_MIN_PROTOCOL_VERSION"], "1")
        self.assertEqual(settings["MAC_DESKTOP_MIN_APP_VERSION"], "0.2")

    def test_upgrade_refuses_a_kept_protocol_version_without_app_version(self):
        self.assertEqual(self.install().returncode, 0)
        (self.root / "systemctl.log").unlink()
        server_env = self.config / "server.env"
        server_env.write_text(server_env.read_text() + "MAC_DESKTOP_MIN_PROTOCOL_VERSION=2\n")
        installed = server_env.read_text()
        result = self.install()
        self.assert_upgrade_refused(result, "MAC_DESKTOP_MIN_APP_VERSION")
        self.assertEqual(server_env.read_text(), installed)

    def test_reinstall_accepts_owned_listener_and_closed_connections(self):
        result = self.install(
            TEST_TCP="\n".join((
                GO_LISTENER,
                "FIN-WAIT-2 0 0 10.0.0.10:9443 198.51.100.10:50000",
                "ESTAB 0 0 10.0.0.10:9443 198.51.100.10:50001 users:((\"other\",pid=51,fd=3))",
                "LISTEN 0 4096 *:5349 *:*",
            )),
            TEST_UDP="\n".join((
                RELAY_SOCKET.format(port=61000, process="turnserver", pid=43),
                RELAY_SOCKET.format(port=60999, process="other", pid=51),
                RELAY_SOCKET.format(port=61100, process="other", pid=51),
            )),
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_foreign_listener_reports_conflict_before_install(self):
        result = self.install(TEST_TCP=GO_LISTENER.replace("pid=42", "pid=51"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Port 9443/tcp is in use", result.stderr)
        self.assertFalse((self.config / "server.env").exists())

    def test_port_conflict_on_upgrade_leaves_the_running_install_alone(self):
        self.assertEqual(self.install().returncode, 0)
        (self.root / "systemctl.log").unlink()
        (self.inputs / "server").write_text("new server")
        result = self.install(TEST_TCP=GO_LISTENER.replace("pid=42", "pid=51"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("resolve the port conflict before installing", result.stderr)
        self.assertEqual((self.installed / "server").read_text(), "server")
        self.assertEqual(self.backup_archives(), [])
        self.assertFalse(any(call.split()[0] in ("restart", "stop", "start", "enable", "daemon-reload")
                             for call in self.systemctl_calls()))

    def test_foreign_udp_socket_at_relay_boundary_reports_conflict(self):
        result = self.install(TEST_UDP=RELAY_SOCKET.format(port=61099, process="other", pid=51))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Port 61099/udp is in use", result.stderr)
        self.assertFalse((self.config / "server.env").exists())

    def test_go_startup_timeout_shows_service_diagnostics(self):
        result = self.install(TEST_GO_READY="0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("mac-desktop.service did not become ready", result.stderr)
        self.assertIn("systemctl status mac-desktop.service", result.stderr)
        self.assertIn("journalctl -u mac-desktop.service", result.stderr)

    def test_coturn_startup_requires_both_udp_and_tcp(self):
        result = self.install(TEST_TURN_UDP="")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("mac-desktop-turn.service did not become ready", result.stderr)
        self.assertIn("systemctl status mac-desktop-turn.service", result.stderr)
        self.assertIn("journalctl -u mac-desktop-turn.service", result.stderr)

    def test_coturn_startup_requires_tls_on_its_private_ipv4(self):
        result = self.install(TEST_TURN_TLS_READY="0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("mac-desktop-turn.service did not become ready", result.stderr)

    def test_coturn_logs_usage_to_a_file_the_go_service_reads(self):
        # DKS-514: coturn's usage lines reach the Go service through a log directory on this machine only.
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)

        config = (self.config / "turnserver.conf").read_text().splitlines()
        self.assertIn("verbose", config)
        self.assertNotIn("Verbose", config)
        self.assertIn(f"log-file={self.turn_logs}/turn.log", config)
        # Without simple-log coturn reopens a dated file at midnight with fopen "w", which does not
        # append, so the Go service could not safely empty it.
        self.assertIn("simple-log", config)
        self.assertNotIn("log-file=stdout", config)
        # The client addresses in coturn's lines stay out of the journal, which has no time limit.
        self.assertIn("no-stdout-log", config)
        # Usage lines need nothing else: no Prometheus, Redis or CLI listener, and no new port.
        for option in ("prometheus", "redis-statsdb", "cli-ip", "cli-port", "cli-password", "Verbose"):
            self.assertFalse(any(line.split("=")[0] == option for line in config), option)
        self.assertIn("cli=0", config)
        self.assertIn("TURN_NO_PROMETHEUS=1 ./configure", (REPO / "deploy/fetch-dependencies.sh").read_text())
        self.assertIn("coturn_version=4.19.2\n", (REPO / "deploy/fetch-dependencies.sh").read_text())

        turn = (self.units / "mac-desktop-turn.service").read_text().splitlines()
        self.assertIn("LogsDirectory=mac-desktop-turn", turn)
        self.assertIn("LogsDirectoryMode=0750", turn)
        self.assertIn("UMask=0007", turn)
        go = (self.units / "mac-desktop.service").read_text().splitlines()
        self.assertIn("SupplementaryGroups=mac-desktop-tls mac-desktop-turn", go)
        self.assertIn(f"Environment=MAC_DESKTOP_TURN_LOG_DIR={self.turn_logs}", go)
        self.assertIn(f"ReadWritePaths=-{self.turn_logs}", go)
        self.assertIn("ProtectSystem=strict", go)

        rule = self.tmpfiles / "mac-desktop-turn.conf"
        self.assertEqual([line for line in rule.read_text().splitlines() if line and not line.startswith("#")],
                         [f"d {self.turn_logs} 0750 mac-desktop-turn mac-desktop-turn 7d"])
        self.assertTrue(self.turn_logs.is_dir())
        calls = self.systemctl_calls()
        # The directory exists before the Go service starts, so ReadWritePaths= applies to it.
        self.assertLess(calls.index(f"systemd-tmpfiles --create {rule}"), calls.index("restart mac-desktop.service"))
        self.assertLess(calls.index(f"systemd-tmpfiles --create {rule}"), calls.index("restart mac-desktop-turn.service"))

    def test_a_timer_bounds_coturns_log_without_the_go_service(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        timer = (self.units / "mac-desktop-turn-log.timer").read_text().splitlines()
        self.assertIn("OnUnitActiveSec=1min", timer)
        service = (self.units / "mac-desktop-turn-log.service").read_text().splitlines()
        self.assertIn("User=mac-desktop-turn", service)
        self.assertIn(f"ExecStart={self.installed}/trim-turn-log", service)
        self.assertIn(f"ReadWritePaths=-{self.turn_logs}", service)
        self.assertIn("enable --now mac-desktop-certificate.timer mac-desktop-turn-log.timer", self.systemctl_calls())

        trim = self.installed / "trim-turn-log"
        log = self.turn_logs / "turn.log"

        def run(size, go_running, **environment):
            with open(log, "wb") as file:
                file.truncate(size)  # sparse: the size is what counts
            result = subprocess.run(["bash", str(trim)],
                                    env={**self.environment, "TEST_TURN_ACTIVE": "1" if go_running else "0", **environment},
                                    capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
            runs.append(result)
            return log.stat().st_size

        runs = []
        self.assertEqual(run(4096, go_running=True), 4096, "the Go service reads and empties a small file itself")
        self.assertEqual(run(4096, go_running=False), 0, "nobody reads the file while the Go service is stopped")
        self.assertEqual(run(129 << 20, go_running=True), 0, "past 128 MiB the file is emptied all the same")
        self.assertEqual(run(128 << 20, go_running=True), 128 << 20)
        self.assertTrue(all(result.stderr == "" for result in runs), [result.stderr for result in runs])
        # A symbolic link in place of the file is left alone.
        log.unlink()
        target = self.root / "elsewhere"
        target.write_text("kept")
        log.symlink_to(target)
        run_result = subprocess.run(["bash", str(trim)], env={**self.environment, "TEST_TURN_ACTIVE": "0"},
                                    capture_output=True, text=True, timeout=30)
        self.assertEqual(run_result.returncode, 0, run_result.stderr)
        self.assertEqual(target.read_text(), "kept")

    def test_trim_turn_log_keeps_the_file_when_systemctl_cannot_tell_whether_the_go_service_runs(self):
        # DKS-583: systemctl in the timer's sandbox may fail, such as when the system bus refuses it. Its
        # exit status is then 1 (EXIT_FAILURE), not 3 (not active): the Go service may well be running
        # and reading the file, so only the 128 MiB limit applies.
        self.assertEqual(self.install().returncode, 0)
        trim = self.installed / "trim-turn-log"
        log = self.turn_logs / "turn.log"
        for status in ("1", "4", "127"):
            for size, kept in ((4096, 4096), (128 << 20, 128 << 20), (129 << 20, 0)):
                with self.subTest(status=status, size=size):
                    with open(log, "wb") as file:
                        file.truncate(size)
                    result = subprocess.run(["bash", str(trim)],
                                            env={**self.environment, "TEST_TURN_ACTIVE": "0", "TEST_IS_ACTIVE_STATUS": status},
                                            capture_output=True, text=True, timeout=30)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(log.stat().st_size, kept)
                    self.assertIn(f"systemctl is-active mac-desktop.service failed (exit status {status})", result.stderr)

    def test_upgrade_backs_up_and_rollback_restores_the_tmpfiles_rule_and_the_log_timer(self):
        self.assertEqual(self.install().returncode, 0)
        (self.inputs / "server").write_text("server 2")
        self.assertEqual(self.install().returncode, 0)
        rule = self.tmpfiles / "mac-desktop-turn.conf"
        timer = self.units / "mac-desktop-turn-log.timer"
        [backup] = self.backup_archives()
        with tarfile.open(backup) as archive:
            names = {name.lstrip("/") for name in archive.getnames()}
            self.assertIn(str(rule).lstrip("/"), names)
            self.assertIn(str(timer).lstrip("/"), names)

        rule.unlink()
        timer.unlink()
        (self.root / "systemctl.log").unlink()
        result = self.install_bundle("--rollback", TEST_TURN_ACTIVE="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(rule.exists() and timer.exists())
        calls = self.systemctl_calls()
        self.assertIn("stop mac-desktop-turn-log.timer mac-desktop-turn-log.service mac-desktop-certificate.timer "
                      "mac-desktop-certificate.service mac-desktop.service mac-desktop-turn.service", calls)
        self.assertIn("enable --now mac-desktop.service mac-desktop-turn.service mac-desktop-certificate.timer "
                      "mac-desktop-turn-log.timer", calls)

    def test_rollback_that_stops_halfway_brings_the_services_and_the_log_timer_back(self):
        self.assertEqual(self.install().returncode, 0)
        (self.inputs / "server").write_text("server 2")
        self.assertEqual(self.install().returncode, 0)
        (self.root / "systemctl.log").unlink()
        result = self.install_bundle("--rollback", TEST_TURN_ACTIVE="1", TEST_DAEMON_RELOAD_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        calls = self.systemctl_calls()
        self.assertEqual(calls[-2:], ["daemon-reload",
                                      "enable --now mac-desktop.service mac-desktop-turn.service "
                                      "mac-desktop-certificate.timer mac-desktop-turn-log.timer"])

    def test_uninstall_removes_the_tmpfiles_rule_the_log_timer_and_coturns_log(self):
        self.assertEqual(self.install().returncode, 0)
        (self.turn_logs / "turn.log").write_text("remote 203.0.113.7:5555\n")
        result = self.uninstall()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.tmpfiles / "mac-desktop-turn.conf").exists())
        self.assertFalse((self.units / "mac-desktop-turn-log.timer").exists())
        self.assertFalse(self.turn_logs.exists())

    def test_coturn_allows_only_its_detected_private_ipv4(self):
        result = self.install(TEST_PRIVATE_IP="10.0.12.34")
        self.assertEqual(result.returncode, 0, result.stderr)

        config = (self.config / "turnserver.conf").read_text().splitlines()
        self.assertIn("external-ip=15.165.83.13/10.0.12.34", config)
        self.assertIn("relay-ip=10.0.12.34", config)
        self.assertEqual([line for line in config if line.startswith("allowed-peer-ip=")],
                         ["allowed-peer-ip=10.0.12.34"])
        self.assertIn("denied-peer-ip=10.0.0.0-10.255.255.255", config)
        self.assertIn("listening-ip=127.0.0.1", config)

    def publish(self, **environment):
        chain = self.inputs / "fullchain.pem"
        key = self.inputs / "privkey.pem"
        chain.write_text("new certificate")
        key.write_text("new certificate")
        return subprocess.run(
            ["bash", str(self.deploy / "publish-certificate.sh"),
             str(chain), str(key), "desktop.dkeepersun.com"],
            env={**self.environment, **environment}, capture_output=True, text=True, timeout=30,
        )

    def test_cert_on_disk_does_not_hide_old_coturn_certificate(self):
        tls = self.config / "tls"
        version = tls / "version.12345678"
        version.mkdir(parents=True)
        (tls / "current").symlink_to(version.name)
        for name in ("fullchain.pem", "privkey.pem"):
            (version / name).write_text("new certificate")
        (self.root / "served-cert").write_text("old certificate")

        result = self.publish(TEST_TURN_ACTIVE="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "served-cert").read_text(), "new certificate")

    def test_stale_certificate_after_restart_fails_and_retries(self):
        tls = self.config / "tls"
        tls.mkdir()
        served = self.root / "served-cert"
        served.write_text("old certificate")

        result = self.publish(TEST_TURN_ACTIVE="1", TEST_CERT_STALE="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("coturn did not serve the published certificate after restart", result.stderr)
        self.assertEqual((tls / "current/fullchain.pem").read_text(), "new certificate")
        self.assertEqual(served.read_text(), "old certificate")

        # Even if the enabled service is now stopped, the timer must retry.
        served.unlink()
        retry = self.publish(TEST_TURN_ENABLED="1")
        self.assertEqual(retry.returncode, 0, retry.stderr)
        self.assertEqual(served.read_text(), "new certificate")

        same = self.publish(TEST_TURN_ACTIVE="1", TEST_RESTART_FAIL="1")
        self.assertEqual(same.returncode, 0, same.stderr)
        self.assertNotIn("restarting coturn", same.stderr)


class DeployBundleTest(unittest.TestCase):
    target = "ec2-user@desktop.dkeepersun.com"

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_bundle_is_the_linux_amd64_server_package(self):
        result = subprocess.run(
            ["bash", "scripts/build-deploy-bundle.sh", "--output", str(self.root)],
            cwd=REPO, capture_output=True, text=True, timeout=600,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        archive = Path(result.stdout.strip())
        project = (REPO / "macOS/RemoteDesktop.xcodeproj/project.pbxproj").read_text()
        version = re.search(r"MARKETING_VERSION = ([0-9.]+);", project).group(1)
        top = f"MacDesktop-Server-{version}-linux-amd64"
        self.assertEqual(archive, self.root / f"{top}.tar.gz")

        digest, name = (archive.parent / (archive.name + ".sha256")).read_text().split()
        self.assertEqual(name, archive.name)
        self.assertEqual(digest, hashlib.sha256(archive.read_bytes()).hexdigest())
        revision = subprocess.check_output(["git", "describe", "--always", "--dirty", "--abbrev=12"],
                                           cwd=REPO, text=True).strip()
        with tarfile.open(archive) as bundle:
            names = set(bundle.getnames())
            sources = list((REPO / "deploy").iterdir())
            self.assertEqual(names, {top, f"{top}/bin", f"{top}/bin/mac-desktop-server", f"{top}/VERSION",
                                     f"{top}/README.md", f"{top}/LICENSE",
                                     *(f"{top}/{source.name}" for source in sources)})
            self.assertEqual({(m.uid, m.gid) for m in bundle.getmembers()}, {(0, 0)})
            self.assertFalse(any(m.pax_headers for m in bundle.getmembers()))
            for source in sources:
                member = bundle.getmember(f"{top}/{source.name}")
                self.assertEqual(member.mode & 0o111, source.stat().st_mode & 0o111, source.name)
            self.assertEqual(bundle.extractfile(f"{top}/VERSION").read().decode(), f"{version} ({revision})\n")
            server = bundle.getmember(f"{top}/bin/mac-desktop-server")
            self.assertTrue(server.mode & 0o100)
            header = bundle.extractfile(server).read(20)
        # ELF, 64-bit, little-endian, x86-64 (e_machine 0x3e).
        self.assertEqual(header[:5], b"\x7fELF\x02")
        self.assertEqual(header[18:20], b"\x3e\x00")

    def deploy(self, *arguments):
        commands = self.root / "bin"
        commands.mkdir(exist_ok=True)
        log = self.root / "calls.log"
        for command in ("ssh", "scp"):
            shim = commands / command
            # Record the call, and the checksum line that scp would copy.
            shim.write_text(f'#!/bin/sh\nprintf "%s\\n" "{command} $*" >> "{log}"\n'
                            f'for f; do case $f in *.sha256) cat "$f" >> "{log}";; esac; done\n')
            shim.chmod(0o755)
        result = subprocess.run(
            ["bash", "scripts/deploy-ec2.sh", *arguments], cwd=REPO, capture_output=True, text=True,
            env={**os.environ, "PATH": f"{commands}:{os.environ['PATH']}"}, timeout=30,
        )
        return result, (log.read_text().splitlines() if log.exists() else [])

    def test_deploy_copies_the_package_and_runs_its_installer_over_ssh(self):
        bundle = self.root / "MacDesktop-Server-0.1.0-linux-amd64.tar.gz"
        bundle.write_text("bundle")
        Path(f"{bundle}.sha256").write_text(f"digest  {bundle.name}\n")
        result, calls = self.deploy("--bundle", str(bundle), self.target)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls[:2], [f"scp -q {bundle} {bundle}.sha256 {self.target}:", f"digest  {bundle.name}"])
        # The test has no terminal on stdin, so no remote terminal is requested.
        self.assertTrue(calls[2].startswith(f"ssh -T {self.target} "), calls)
        remote = calls[2].split(" ", 3)[3]
        self.assertTrue(remote.startswith(f"set -e; sha256sum -c '{bundle.name}.sha256'; "), remote)
        self.assertIn(f"tar -xzf '{bundle.name}' -C mac-desktop-bundle", remote)
        self.assertTrue(remote.endswith(
            "sudo bash mac-desktop-bundle/MacDesktop-Server-0.1.0-linux-amd64/install.sh"), remote)
        self.assertEqual(len(calls), 3)

    def test_deploy_takes_the_checksum_of_a_release_package_from_sha256sums(self):
        release = self.root / "0.1.0"
        release.mkdir()
        bundle = release / "MacDesktop-Server-0.1.0-linux-amd64.tar.gz"
        bundle.write_text("bundle")
        (release / "SHA256SUMS").write_text(
            f"aaaa  MacDesktop-Host-0.1.0.dmg\nbbbb  {bundle.name}\ncccc  {bundle.name}.partial\n")
        result, calls = self.deploy("--bundle", str(bundle), self.target)
        self.assertEqual(result.returncode, 0, result.stderr)
        scp = calls[0].split(" ")
        self.assertEqual(scp[:3], ["scp", "-q", str(bundle)])
        self.assertEqual(Path(scp[3]).name, f"{bundle.name}.sha256")
        self.assertEqual(calls[1], f"bbbb  {bundle.name}")
        self.assertTrue(calls[2].endswith(
            "sudo bash mac-desktop-bundle/MacDesktop-Server-0.1.0-linux-amd64/install.sh"), calls)

    def test_deploy_requires_the_bundle_checksum(self):
        bundle = self.root / "MacDesktop-Server-0.1.0-linux-amd64.tar.gz"
        bundle.write_text("bundle")
        (self.root / "SHA256SUMS").write_text("aaaa  MacDesktop-Host-0.1.0.dmg\n")
        result, calls = self.deploy("--bundle", str(bundle), self.target)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no checksum", result.stderr)
        self.assertEqual(calls, [])

    def test_rollback_runs_the_installed_script_over_ssh(self):
        result, calls = self.deploy("--rollback", self.target)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, [f"ssh -T {self.target} "
                                 "sudo bash /usr/local/lib/mac-desktop/install.sh --rollback"])

    def test_deploy_rejects_files_that_are_not_linux_amd64_server_packages(self):
        for name in ("notes; rm -rf ~.tar.gz", "MacDesktop-Server-0.1.0-linux-arm64.tar.gz",
                     "mac-desktop-deploy-0123456789ab-linux-amd64.tar.gz"):
            with self.subTest(name=name):
                other = self.root / name
                other.write_text("not a bundle")
                Path(f"{other}.sha256").write_text(f"digest  {name}\n")
                result, calls = self.deploy("--bundle", str(other), self.target)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("is not a MacDesktop-Server-<version>-linux-amd64.tar.gz package", result.stderr)
                self.assertEqual(calls, [])

    def test_deploy_requires_a_target(self):
        result, calls = self.deploy()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("usage:", result.stderr)
        self.assertEqual(calls, [])


COMMANDS = r"""
import hashlib
import os
import re
from pathlib import Path
import shutil
import sys

command = Path(sys.argv[0]).name
args = sys.argv[1:]
root = Path(os.environ["TEST_ROOT"])
env = os.environ.get

if command == "uname":
    print(env("TEST_MACHINE", "x86_64") if args == ["-m"] else "Linux")
elif command == "id":
    print(env("TEST_UID", "0"))
elif command == "stat":
    print("0:600")
elif command == "ss":
    tcp = any("t" in arg for arg in args if arg.startswith("-"))
    if not any(arg.startswith("sport") for arg in args):
        print(env("TEST_TCP" if tcp else "TEST_UDP", ""))
    else:
        print(env("TEST_TURN_TCP" if tcp else "TEST_TURN_UDP", ""))
elif command == "systemctl":
    with open(root / "systemctl.log", "a") as log:
        print(" ".join(args), file=log)
    action, *options = args
    if action == "show":
        print("42" if options[-1] == "mac-desktop.service" else "43")
    elif action == "is-active":
        # systemctl's exit status: 0 active, 3 not active, 1 when it could not tell (DKS-583).
        if env("TEST_IS_ACTIVE_STATUS"):
            print("Failed to connect to bus: Permission denied", file=sys.stderr)
            sys.exit(int(env("TEST_IS_ACTIVE_STATUS")))
        sys.exit(0 if env("TEST_TURN_ACTIVE") == "1" else 3)
    elif action == "daemon-reload" and env("TEST_DAEMON_RELOAD_FAIL") == "1":
        sys.exit(1)
    elif action in ("enable", "disable"):
        # What WantedBy= does: a link in the target's .wants directory to the unit file.
        units = root / "etc/systemd/system"
        for unit in (option for option in options if not option.startswith("-")):
            wants = units / ("timers.target.wants" if unit.endswith(".timer") else "multi-user.target.wants") / unit
            if action == "disable":
                if wants.is_symlink():
                    wants.unlink()
            elif (units / unit).exists() and not wants.is_symlink():
                wants.parent.mkdir(exist_ok=True)
                wants.symlink_to(units / unit)
    elif action == "is-enabled":
        sys.exit(env("TEST_TURN_ENABLED") != "1")
    elif action == "restart":
        if env("TEST_RESTART_FAIL") == "1":
            sys.exit(1)
        if options[-1] == "mac-desktop-turn.service" and env("TEST_CERT_STALE") != "1":
            source = root / "etc/mac-desktop/tls/current/fullchain.pem"
            if source.exists():
                shutil.copyfile(source, root / "served-cert")
    elif action == "status":
        print("systemctl status", options[-1])
elif command == "systemd-tmpfiles":
    with open(root / "systemctl.log", "a") as log:
        print("systemd-tmpfiles", " ".join(args), file=log)
    assert args[0] == "--create", args
    for line in Path(args[1]).read_text().splitlines():
        if line.startswith("d "):
            Path(line.split()[1]).mkdir(parents=True, exist_ok=True)
elif command == "journalctl":
    print("journalctl", " ".join(args))
elif command == "ip":
    print("198.51.100.1 via 10.0.0.1 dev eth0 src", env("TEST_PRIVATE_IP"))
elif command == "curl":
    if "-o" in args:
        with open(root / "curl.log", "a") as log:
            print(args[-1], file=log)
        Path(args[args.index("-o") + 1]).write_bytes(b"unexpected download")
        sys.exit(0)
    sys.exit(env("TEST_GO_READY") != "1")
elif command == "sha256sum":
    assert args == ["-c", "--status", "-"], args
    expected, path = sys.stdin.read().split()
    sys.exit(hashlib.sha256(Path(path).read_bytes()).hexdigest() != expected)
elif command == "dnf":
    (root / "dnf.log").write_text(" ".join(args))
elif command == "mv":
    Path(args[-2]).replace(args[-1])
elif command == "timeout":
    os.execvp(args[1], args[1:])
elif command == "openssl":
    action, *options = args
    if action == "rand":
        assert options == ["-hex", "32"], options
        print(os.urandom(32).hex())
    elif action == "s_client":
        if "-verify_return_error" in options:
            assert options[options.index("-connect") + 1] == f"{env('TEST_PRIVATE_IP')}:5349", options
            sys.exit(env("TEST_TURN_TLS_READY") != "1")
        assert options[options.index("-connect") + 1] == "127.0.0.1:5349", options
        print((root / "served-cert").read_text())
    elif "-in" in options:
        print(Path(options[options.index("-in") + 1]).read_text())
    elif action == "x509":
        print(sys.stdin.read(), end="")
elif command == "install":
    if "-d" in args:
        Path(args[-1]).mkdir(parents=True, exist_ok=True)
    elif Path(args[-1]).is_dir():
        sources = args[args.index("-g") + 2:-1]
        for source in sources:
            shutil.copyfile(source, Path(args[-1]) / Path(source).name)
    else:
        shutil.copyfile(args[-2], args[-1])
"""


if __name__ == "__main__":
    unittest.main()
