"""Exercise the deployment entry points without root, systemd or EC2."""

import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

REPO = Path(__file__).resolve().parents[1]
GO_LISTENER = "LISTEN 0 4096 *:9443 *:* users:((\"server\",pid=42,fd=3))"
TURN_TCP = "LISTEN 0 1024 10.0.0.10:3478 0.0.0.0:* users:((\"turnserver\",pid=43,fd=3))"
TURN_UDP = "UNCONN 0 0 10.0.0.10:3478 0.0.0.0:* users:((\"turnserver\",pid=43,fd=4))"
RELAY_SOCKET = "UNCONN 0 0 10.0.0.10:{port} 0.0.0.0:* users:((\"{process}\",pid={pid},fd=9))"


class WeakNetworkTest(unittest.TestCase):
    def test_shell_syntax_and_shellcheck(self):
        for command in (["bash", "-n"], ["shellcheck"]):
            result = subprocess.run(
                [*command, "scripts/weak-network.sh"], cwd=REPO, capture_output=True, text=True, timeout=5,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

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

    def simulated_session(self, root, stop):
        script = root / "weak-network.sh"
        source = (REPO / "scripts/weak-network.sh").read_text()
        script.write_text(source.replace("/var/run/mac-desktop-weak-network", str(root / "state"))
                          .replace("/sbin/pfctl", str(root / "pfctl"))
                          .replace("/usr/sbin/dnctl", str(root / "dnctl"))
                          .replace('rmdir "$state"', f'"{root / "rmdir"}" "$state"')
                          .replace("(( EUID == 0 ))", "true"))
        shim = root / "shim"
        shim.write_text(f"#!{sys.executable}\n" + WEAK_NETWORK_COMMANDS)
        shim.chmod(0o755)
        for command in ("pfctl", "dnctl", "rmdir"):
            (root / command).symlink_to(shim)
        return ["bash", str(script)], {**os.environ, "TEST_ROOT": str(root), "TEST_STOP": stop}

    def test_recovers_an_abandoned_directory_before_any_setup(self):
        (REPO / ".cache").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=REPO / ".cache") as temporary:
            root = Path(temporary)
            command, env = self.simulated_session(root, "empty")
            (root / "state").mkdir()
            restored = subprocess.run([*command, "--restore"], env=env, capture_output=True, text=True, timeout=8)
            self.assertEqual(restored.returncode, 0, restored.stderr)
            self.assertFalse((root / "state").exists())
            self.assertFalse((root / "calls").exists())

    def test_restores_only_its_rules_pipes_and_pf_reference(self):
        (REPO / ".cache").mkdir(exist_ok=True)
        for stop in ("interrupt", "restore", "load-error", "enable-interrupt", "killed", "late-restore"):
            with self.subTest(stop=stop), tempfile.TemporaryDirectory(dir=REPO / ".cache") as temporary:
                root = Path(temporary)
                command, env = self.simulated_session(root, stop)
                process = subprocess.Popen(
                    [*command, "wan-fair", "192.0.2.1", "192.0.2.2"],
                    env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True,
                )
                try:
                    if stop != "load-error":
                        marker = "enabling" if stop == "enable-interrupt" else "loaded"
                        deadline = time.monotonic() + 5
                        while not (root / marker).exists() and process.poll() is None and time.monotonic() < deadline:
                            time.sleep(0.02)
                        self.assertTrue((root / marker).exists(), f"mock PF did not reach {marker}")
                        if stop in ("interrupt", "enable-interrupt"):
                            os.killpg(process.pid, signal.SIGINT)
                        elif stop in ("killed", "late-restore"):
                            os.killpg(process.pid, signal.SIGKILL)
                            process.wait(timeout=5)
                            first = subprocess.Popen([*command, "--restore"], env=env, stderr=subprocess.PIPE, text=True)
                            if stop == "late-restore":
                                deadline = time.monotonic() + 5
                                while not (root / "removing").exists() and time.monotonic() < deadline:
                                    time.sleep(0.02)
                                self.assertTrue((root / "removing").exists(), "first restore did not reach rmdir")
                            second = subprocess.run([*command, "--restore"], env=env, capture_output=True, text=True, timeout=8)
                            _, first_error = first.communicate(timeout=8)
                            self.assertEqual(first.returncode, 0, first_error)
                            self.assertEqual(second.returncode, 0, second.stderr)
                        else:
                            restored = subprocess.run([*command, "--restore"], env=env, timeout=8)
                            self.assertEqual(restored.returncode, 0)
                    _, errors = process.communicate(timeout=8)
                    expected_exit = {"interrupt": 130, "restore": 0, "load-error": 1,
                                     "enable-interrupt": 130, "killed": -signal.SIGKILL,
                                     "late-restore": -signal.SIGKILL}
                    self.assertEqual(process.returncode, expected_exit[stop], errors)
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.wait(timeout=5)
                    process.stdout.close()
                    process.stderr.close()
                self.assertFalse((root / "state").exists())
                clear_anchor = "pfctl -a com.apple/mac-desktop-weak-network -F dummynet\n"
                calls = (root / "calls").read_text()
                self.assertEqual(calls.count("pfctl -X 216\n"), 1)
                self.assertEqual(calls.count(clear_anchor), 0 if stop == "enable-interrupt" else 1)
                self.assertTrue(calls.endswith(
                    ("" if stop == "enable-interrupt" else clear_anchor) +
                    "dnctl pipe show 42870\n"
                    "dnctl pipe delete 42870\n"
                    "dnctl pipe show 42871\n"
                    "dnctl pipe delete 42871\n"
                    "pfctl -X 216\n"
                ))


WEAK_NETWORK_COMMANDS = """
import os
from pathlib import Path
import sys
import time

root = Path(os.environ["TEST_ROOT"])
name = Path(sys.argv[0]).name
args = sys.argv[1:]
if name == "rmdir":
    removing = root / "removing"
    if os.environ["TEST_STOP"] == "late-restore" and not removing.exists():
        removing.touch()
        deadline = time.monotonic() + 1
        while not (root / "state" / "stop").exists() and time.monotonic() < deadline:
            time.sleep(0.02)
    os.rmdir(args[0])
    sys.exit(0)
with (root / "calls").open("a") as log:
    print(name, *args, file=log)
if name == "pfctl":
    if args == ["-s", "dummynet"]:
        print('dummynet-anchor "com.apple/*"')
    elif args == ["-E"]:
        if os.environ["TEST_STOP"] == "enable-interrupt":
            (root / "enabling").touch()
            time.sleep(0.5)
        print("Token : 216", file=sys.stderr)
    elif args[-2:] == ["-F", "dummynet"]:
        assert args[:2] == ["-a", "com.apple/mac-desktop-weak-network"]
        if os.environ["TEST_STOP"] == "killed":
            time.sleep(0.2)
        (root / "loaded").unlink(missing_ok=True)
    elif "-f" in args and "-n" not in args:
        if os.environ["TEST_STOP"] == "load-error":
            sys.exit(1)
        (root / "loaded").touch()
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
        for directory in (self.deploy, self.commands, self.config, self.units, self.trust.parent):
            directory.mkdir(parents=True)
        self.trust.touch()
        (self.config / "acme.env").touch()
        for source in (REPO / "deploy").iterdir():
            body = source.read_text()
            for path in ("/etc/mac-desktop", "/etc/systemd/system", "/usr/local/lib/mac-desktop",
                         "/etc/pki/tls/certs/ca-bundle.crt"):
                body = body.replace(path, str(self.root) + path)
            (self.deploy / source.name).write_text(body)
        self.inputs = self.root / "inputs"
        self.inputs.mkdir()
        for binary in ("server", "turnserver", "lego"):
            (self.inputs / binary).touch(mode=0o755)
        inputs = (self.deploy / "env.example").read_text()
        inputs = inputs.replace("MAC_DESKTOP_ACCESS_KEY=\n", f"MAC_DESKTOP_ACCESS_KEY={'0' * 64}\n")
        inputs = inputs.replace("TURN_SHARED_SECRET=\n", f"TURN_SHARED_SECRET={'1' * 64}\n")
        (self.inputs / "deploy.env").write_text(inputs)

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
                        "mv", "chgrp", "ip", "curl", "journalctl", "timeout", "openssl"):
            (self.commands / command).symlink_to(shim)

    def install(self, **environment):
        return subprocess.run(
            ["bash", str(self.deploy / "install.sh"),
             *(str(self.inputs / name) for name in ("server", "turnserver", "lego", "deploy.env"))],
            env={**self.environment, **environment}, capture_output=True, text=True, timeout=30,
        )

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


COMMANDS = r"""
import os
from pathlib import Path
import shutil
import sys

command = Path(sys.argv[0]).name
args = sys.argv[1:]
root = Path(os.environ["TEST_ROOT"])
env = os.environ.get

if command == "uname":
    print("Linux")
elif command == "id":
    print("0")
elif command == "stat":
    print("0:600")
elif command == "ss":
    tcp = any("t" in arg for arg in args if arg.startswith("-"))
    if not any(arg.startswith("sport") for arg in args):
        print(env("TEST_TCP" if tcp else "TEST_UDP", ""))
    else:
        print(env("TEST_TURN_TCP" if tcp else "TEST_TURN_UDP", ""))
elif command == "systemctl":
    action, *options = args
    if action == "show":
        print("42" if options[-1] == "mac-desktop.service" else "43")
    elif action == "is-active":
        sys.exit(env("TEST_TURN_ACTIVE") != "1")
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
elif command == "journalctl":
    print("journalctl", " ".join(args))
elif command == "ip":
    print("198.51.100.1 via 10.0.0.1 dev eth0 src", env("TEST_PRIVATE_IP"))
elif command == "curl":
    sys.exit(env("TEST_GO_READY") != "1")
elif command == "mv":
    Path(args[-2]).replace(args[-1])
elif command == "timeout":
    os.execvp(args[1], args[1:])
elif command == "openssl":
    action, *options = args
    if action == "s_client":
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
