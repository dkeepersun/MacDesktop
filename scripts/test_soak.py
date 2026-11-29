"""Exercise scripts/soak.sh with fake ps, lsof, log, ssh, sudo and xcrun and a virtual clock.

Not part of scripts/verify.sh; run it with python3 scripts/test_soak.py.
"""

import csv
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

REPO = Path(__file__).resolve().parents[1]
SOAK = REPO / "scripts/soak.sh"
FAKE_START = 1_800_000_000.0
STATISTICS = (
    "控制端会话诊断\n帧率：58.5 fps\n码率：12 Mb/s\n输入回显平均：12 ms\n输入回显最大：40 ms\n"
    "主机画面\n采集帧率：30 fps\n发送帧率：29 fps"
)

spec = importlib.util.spec_from_file_location("soak", REPO / "scripts/soak.py")
soak = importlib.util.module_from_spec(spec)
spec.loader.exec_module(soak)

# One shim stands in for every external command; it records each call and reads its
# behaviour from $TEST_ROOT/config.json.
FAKE_COMMANDS = r'''
import json, os, shlex, signal, sys, time
from pathlib import Path

root = Path(os.environ["TEST_ROOT"])
config = json.loads((root / "config.json").read_text())
name, args = Path(sys.argv[0]).name, sys.argv[1:]
with open(root / "calls", "a") as calls:
    calls.write(json.dumps([name, *args]) + "\n")

def next_index(key):
    counter = root / f"count-{key}"
    index = int(counter.read_text()) if counter.exists() else 0
    counter.write_text(str(index + 1))
    return index

pids = {"MacDesktop Host": "101", "MacDesktop Controller": "202"}
if name == "ssh":
    # The last argument is the remote command line; run it here through the same shims.
    command = shlex.split(args[-1])
    os.execvp(command[0], command)
elif name == "pgrep":
    process = args[-1]
    if process in config.get("missing", []):
        sys.exit(1)
    print(pids[process])
elif name == "ps" and args[0] == "-o":
    pid = args[-1]
    start, step = config["rss"][pid]
    print(f"  {start + step * next_index('rss-' + pid)}")
elif name == "ps" and args[0] == "-M":
    print("USER PID TT %CPU STAT PRI STIME UTIME COMMAND")
    for _ in range(5):
        print("dk 101 ?? 0.0 S 31T 0:00.01 0:00.02 App")
elif name == "lsof":
    print("COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME")
    for fd in range(7):
        print(f"App 101 dk {fd}u REG 1,4 0 1 /dev/null")
    sys.exit(1)
elif name == "log":
    side = "host" if "com.dkeepersun.macdesktop.host" in args[args.index("--predicate") + 1] else "controller"
    index = next_index("log-" + side)
    batches = config.get("logs", {}).get(side, [])
    print("not json")
    print(json.dumps({"timestamp": "2020-01-01 00:00:00.000000+0000", "machTimestamp": 1,
                      "eventMessage": "Session ended reason=beforeStart"}))
    # Repeat the previous batch, as an overlapping --start window would.
    for batch_index in (index - 1, index):
        if 0 <= batch_index < len(batches):
            for position, message in enumerate(batches[batch_index]):
                print(json.dumps({"machTimestamp": 1000 * batch_index + position, "processID": 7,
                                  "eventMessage": message}))
    print(json.dumps({"count": 3, "finished": 1}))
elif name == "sudo":
    if args == ["-v"]:
        sys.exit(config.get("sudo_validate_exit", 0))
    if args == ["-n", "-v"]:
        sys.exit(0)
    if args[-1] == "--restore":
        (root / "restored").touch()
        sys.exit(0)
    print(f"{args[2]} active for UDP between {args[3]} and {args[4]}. Ctrl+C or --restore ends it.", flush=True)
    deadline = time.monotonic() + 30
    while not (root / "restored").exists() and time.monotonic() < deadline:
        time.sleep(0.02)
elif name == "xcrun" and args[2] == "held":
    print(config.get("held", ""), end="")
    sys.exit(config.get("held_exit", 0))
elif name == "xcrun" and args[2] == "drive":
    def stop(signum, frame):
        (root / "drive-stopped").touch()
        sys.exit(0)
    signal.signal(signal.SIGTERM, stop)
    print("drive started", flush=True)
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        time.sleep(0.02)
else:
    sys.exit(f"unexpected fake call: {name} {args}")
'''


class UnitTest(unittest.TestCase):
    def test_parses_durations(self):
        for text, seconds in (("8h", 28800), ("5m", 300), ("90s", 90), ("1h30m", 5400), ("2s", 2), ("90", 90)):
            with self.subTest(text=text):
                self.assertEqual(soak.parse_duration(text), seconds)
        for text in ("", "5x", "0s", "m", "1.5h"):
            with self.subTest(text=text), self.assertRaises(Exception):
                soak.parse_duration(text)

    def test_least_squares_slope(self):
        self.assertAlmostEqual(soak.linear_slope([(0, 100), (1, 150), (2, 200)]), 50)
        self.assertAlmostEqual(soak.linear_slope([(0, 100), (1, 110), (2, 100), (3, 110)]), 2.0)
        self.assertIsNone(soak.linear_slope([(0, 100)]))
        self.assertIsNone(soak.linear_slope([(1, 100), (1, 200)]))

    def test_parses_session_statistics(self):
        self.assertEqual(soak.parse_statistics(STATISTICS), {"fps": 58.5, "rtt_avg": 12, "rtt_max": 40})
        values = soak.parse_statistics("采集帧率：30 fps\n帧率：58,5 fps\n输入回显平均：—\n输入回显最大：—")
        self.assertEqual(values, {"fps": 58.5, "rtt_avg": None, "rtt_max": None})

    def test_counts_interval_events(self):
        events = soak.interval_events(
            ["Session reconnect reason=iceFailed elapsed=2 seconds", "Session reconnect recovered after=3.2s",
             "Session ended reason=hostOffline", "unrelated"],
            ["Session ended reason=peerEnded"],
        )
        self.assertEqual(events["reconnects"], {"iceFailed": 1})
        self.assertEqual(events["recoveries"], [3.2])
        self.assertEqual(events["controller_ended"], {"hostOffline": 1})
        self.assertEqual(events["host_ended"], {"peerEnded": 1})

    def summary_info(self, **overrides):
        info = {"started": "2027-01-15 08:00:00", "planned": 7200, "interval": 60, "host_location": "本机",
                "network": "off", "input": "开启", "host_process": "MacDesktop Host", "controller_process": "MacDesktop Controller",
                "max_memory_slope": 50, "recoveries": [], "held": [], "warnings": [], "log_failures": {}}
        info.update(overrides)
        return info

    def summary_rows(self, host_rss, step=3600):
        empty = dict.fromkeys(soak.CSV_COLUMNS, "")
        return [{**empty, "elapsed_s": str(index * step), "host_pid": "101", "host_rss_mb": str(rss),
                 "controller_pid": "202", "controller_rss_mb": "200"} for index, rss in enumerate(host_rss)]

    def test_summary_threshold_and_slope_edge_cases(self):
        text, failures = soak.summarize(self.summary_rows([100, 140, 180]), self.summary_info())
        self.assertEqual(failures, [])
        self.assertIn("斜率 +40.0 MB/小时", text)
        self.assertEqual(text.splitlines()[-1], "PASS")
        text, failures = soak.summarize(self.summary_rows([100, 151]), self.summary_info())
        self.assertEqual(len(failures), 1)
        self.assertIn("FAIL：主机 MacDesktop Host 内存每小时增长 51.0 MB", text)
        text, failures = soak.summarize(self.summary_rows([100]), self.summary_info(log_failures={"主机": 2}))
        self.assertEqual(failures, [])
        self.assertIn("样本不足 2 个，无法计算斜率", text)
        self.assertIn("主机统一日志读取失败 2 次", text)
        text, failures = soak.summarize([], self.summary_info(held=None, interrupted=True))
        self.assertIn("样本数：0", text)
        self.assertIn("被中断", text)

    def test_short_runs_judge_the_slope_and_flag_it_as_noisy(self):
        # 5 MB in 5 minutes is 60 MB per hour: a 5m run fails on it too, as the ticket asks.
        text, failures = soak.summarize(self.summary_rows([100, 102, 105], step=150), self.summary_info())
        self.assertEqual(failures, ["主机 MacDesktop Host 内存每小时增长 60.0 MB，超过 50 MB"])
        self.assertIn("斜率 +60.0 MB/小时（采样不足 30 分钟，受预热影响大）", text)
        text, failures = soak.summarize(self.summary_rows([100, 101, 102], step=150), self.summary_info())
        self.assertEqual(failures, [])
        self.assertEqual(text.splitlines()[-1], "PASS")

    def test_an_app_that_quits_or_restarts_fails(self):
        rows = self.summary_rows([100, 100, 100])
        rows[1]["host_pid"] = rows[1]["host_rss_mb"] = ""
        text, failures = soak.summarize(rows, self.summary_info())
        self.assertIn("主机 MacDesktop Host 在 1/3 个样本里没有找到进程，App 可能退出或崩溃过", failures)
        rows = self.summary_rows([100, 100, 100])
        rows[2]["controller_pid"] = "303"
        text, failures = soak.summarize(rows, self.summary_info())
        self.assertEqual(failures, ["控制端 MacDesktop Controller 运行期间进程号变化（202, 303），App 重启过"])
        self.assertTrue(text.splitlines()[-1].startswith("FAIL："))


class SoakRunTest(unittest.TestCase):
    def setUp(self):
        (REPO / ".build").mkdir(exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(dir=REPO / ".build", prefix="test-soak-")
        self.root = Path(self.temporary.name)
        commands = self.root / "bin"
        commands.mkdir()
        shim = commands / "shim"
        shim.write_text(f"#!{sys.executable} -S\n" + FAKE_COMMANDS)
        shim.chmod(0o755)
        for command in ("pgrep", "ps", "lsof", "log", "ssh", "sudo", "xcrun"):
            (commands / command).symlink_to(shim)
        self.statistics = self.root / "home" / soak.STATISTICS_FILE
        self.statistics.parent.mkdir(parents=True)
        self.statistics.write_text(json.dumps({"sessionStatistics": STATISTICS, "logEntries": []}))
        os.utime(self.statistics, (FAKE_START, FAKE_START))
        self.output = self.root / "out"
        self.environment = {
            **os.environ, "PATH": f"{commands}:{os.environ['PATH']}", "TEST_ROOT": str(self.root),
            "SOAK_STATISTICS_FILE": str(self.statistics), "SOAK_FAKE_CLOCK": str(FAKE_START),
        }
        self.config = {"rss": {"101": [102400, 0], "202": [204800, 0]}}

    def tearDown(self):
        self.temporary.cleanup()

    def run_soak(self, *arguments, fake_clock=True):
        (self.root / "config.json").write_text(json.dumps(self.config))
        environment = dict(self.environment)
        if not fake_clock:
            del environment["SOAK_FAKE_CLOCK"]
        return subprocess.run(
            ["bash", str(SOAK), "--output", str(self.output), *arguments],
            env=environment, capture_output=True, text=True, timeout=60,
        )

    def calls(self):
        path = self.root / "calls"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def rows(self):
        with open(self.output / "samples.csv", newline="") as samples:
            return list(csv.DictReader(samples))

    def summary(self):
        return (self.output / "summary.txt").read_text()

    def test_help_explains_both_setups_outputs_and_exit_codes(self):
        result = subprocess.run(["bash", str(SOAK), "--help"], capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        for text in ("两台 Mac", "单机", "--host-ssh", "免密", "--host-repo", "文本编辑", "键盘捕获", "辅助功能",
                     "--network", "sudo", "--duration", "5m", "samples.csv", "summary.txt", "--max-memory-slope",
                     "退出码", "verify.sh"):
            self.assertIn(text, result.stdout)

    def test_rejects_bad_arguments_with_exit_code_2(self):
        for arguments in (["--duration", "5x"], ["--duration", "0s"], ["--interval", "0"], ["--network", "bogus"],
                          ["--network", "wan-fair"], ["--network-host-ip", "192.0.2.1"], ["--unknown"]):
            with self.subTest(arguments=arguments):
                result = self.run_soak(*arguments)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn("参数错误", result.stderr)
                self.assertFalse(self.output.exists())

    def test_short_run_writes_samples_and_summary(self):
        self.config["logs"] = {
            "controller": [
                [],
                ["Session reconnect reason=iceFailed elapsed=2 seconds",
                 "Session reconnect reason=iceFailed elapsed=4 seconds"],
                ["Session reconnect recovered after=3.2s", "Session ended reason=networkInterrupted"],
                ["Session reconnect reason=signalingLost elapsed=1 seconds", "Session reconnect recovered after=1.5s"],
            ],
            "host": [[], [], ["Session ended reason=peerEnded"], ["Session ended reason=someNewCode"]],
        }
        result = self.run_soak("--duration", "3s", "--interval", "1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        rows = self.rows()
        self.assertEqual(list(rows[0]), list(soak.CSV_COLUMNS))
        self.assertEqual([row["elapsed_s"] for row in rows], ["0.0", "1.0", "2.0", "3.0"])
        first = rows[0]
        self.assertEqual((first["host_pid"], first["host_rss_mb"], first["host_threads"], first["host_fds"]),
                         ("101", "100.0", "5", "7"))
        self.assertEqual((first["controller_rss_mb"], first["controller_threads"], first["controller_fds"]),
                         ("200.0", "5", "7"))
        self.assertEqual((first["input_rtt_avg_ms"], first["input_rtt_max_ms"], first["fps"]), ("12.0", "40.0", "58.5"))
        self.assertEqual([row["reconnect_triggers"] for row in rows], ["0", "2", "0", "1"])
        self.assertEqual(rows[1]["reconnect_reasons"], "iceFailed:2")
        self.assertEqual([row["reconnect_recoveries"] for row in rows], ["0", "0", "1", "1"])
        self.assertEqual(rows[2]["reconnect_max_recovery_s"], "3.2")
        self.assertEqual(rows[2]["controller_disconnect_reasons"], "networkInterrupted:1")
        self.assertEqual([row["host_disconnects"] for row in rows], ["0", "0", "1", "1"])
        self.assertEqual(rows[3]["host_disconnect_reasons"], "someNewCode:1")
        self.assertEqual({row["input_running"] for row in rows}, {"1"})

        summary = self.summary()
        self.assertIn(summary, result.stdout)
        for text in ("样本数：4", "主机 MacDesktop Host：起 100.0 MB → 止 100.0 MB，斜率 +0.0 MB/小时",
                     "控制端 MacDesktop Controller：起 200.0 MB → 止 200.0 MB", "线程数：主机 5 → 5，控制端 5 → 5",
                     "文件描述符数：主机 7 → 7", "自动重连：触发 3 次（iceFailed×2、signalingLost×1）",
                     "成功 2 次，恢复用时 平均 2.4 秒，最大 3.2 秒", "断开（控制端）：1 次（networkInterrupted×1）",
                     "断开（主机）：2 次", "peerEnded×1", "someNewCode×1",
                     "输入回显 RTT：平均 12.0 ms，最大 40.0 ms", "帧率：平均 58.5 fps，最低 58.5 fps", "卡键：无"):
            self.assertIn(text, summary)
        self.assertNotIn("beforeStart", summary)
        self.assertEqual(summary.splitlines()[-1], "PASS")

        calls = self.calls()
        self.assertFalse(any(call[0] in ("ssh", "sudo") for call in calls))
        drive = [call for call in calls if call[:1] == ["xcrun"] and "drive" in call]
        self.assertEqual(drive, [["xcrun", "swift", str(REPO / "scripts/soak_input.swift"), "drive", "--seconds", "4",
                                  "--owner", "MacDesktop Controller"]])
        self.assertTrue((self.root / "drive-stopped").exists())
        self.assertIn(["xcrun", "swift", str(REPO / "scripts/soak_input.swift"), "held"], calls)
        log_calls = [call for call in calls if call[0] == "log"]
        self.assertEqual(log_calls[0][:6], ["log", "show", "--style", "ndjson", "--info", "--predicate"])
        # Only the App's own lines: test runners log under the same subsystem.
        self.assertEqual(sorted(call[6] for call in log_calls[:2]), [
            'subsystem == "com.dkeepersun.macdesktop.controller" AND process == "MacDesktop Controller"',
            'subsystem == "com.dkeepersun.macdesktop.host" AND process == "MacDesktop Host"',
        ])
        self.assertIn("--start", log_calls[0])

    def test_memory_growth_over_threshold_fails(self):
        # 100 MB more on every sample, one sample every 20 minutes: 300 MB per hour.
        self.config["rss"]["101"] = [102400, 102400]
        result = self.run_soak("--duration", "1h", "--interval", "1200", "--no-input")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(len(self.rows()), 4)
        summary = self.summary()
        self.assertIn("主机 MacDesktop Host：起 100.0 MB → 止 400.0 MB，斜率 +300.0 MB/小时", summary)
        self.assertIn("控制端 MacDesktop Controller：起 200.0 MB → 止 200.0 MB，斜率 +0.0 MB/小时", summary)
        self.assertTrue(summary.splitlines()[-1].startswith("FAIL："))
        self.assertIn("主机 MacDesktop Host 内存每小时增长 300.0 MB，超过 50 MB", summary.splitlines()[-1])

        # 8 MB per 20 minutes is 24 MB per hour: under the default, over a custom threshold.
        self.config["rss"]["101"] = [102400, 8192]
        result = self.run_soak("--duration", "1h", "--interval", "1200", "--no-input", "--max-memory-slope", "20")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("超过 20 MB", self.summary())

    def test_held_key_fails_and_failed_check_warns(self):
        self.config["held"] = "key 56\nbutton 0\n"
        result = self.run_soak("--duration", "2s", "--interval", "1")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("卡键：有（key 56, button 0）", self.summary())
        self.assertIn("结束时主机上仍按着：key 56, button 0", self.summary().splitlines()[-1])

        self.config.update(held="", held_exit=1)
        result = self.run_soak("--duration", "2s", "--interval", "1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("卡键检查失败", self.summary())

    def test_missing_process_leaves_columns_empty_and_fails(self):
        self.config["missing"] = ["MacDesktop Host"]
        self.statistics.unlink()
        result = self.run_soak("--duration", "2s", "--interval", "1", "--no-input")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        row = self.rows()[0]
        self.assertEqual([row[column] for column in ("host_pid", "host_rss_mb", "host_threads", "host_fds")],
                         ["", "", "", ""])
        self.assertEqual(row["controller_rss_mb"], "200.0")
        self.assertEqual((row["fps"], row["input_running"]), ("", ""))
        summary = self.summary()
        self.assertIn("主机 MacDesktop Host：没有数据", summary)
        self.assertIn("FAIL：主机 MacDesktop Host 一直没有找到进程，请先启动 App 并建立会话", summary)
        self.assertIn("没有读到控制端会话统计", summary)
        self.assertFalse(any("drive" in call for call in self.calls()))

    def test_stale_statistics_are_ignored(self):
        os.utime(self.statistics, (FAKE_START - 600, FAKE_START - 600))
        result = self.run_soak("--duration", "2s", "--interval", "1", "--no-input")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual({row["fps"] for row in self.rows()}, {""})

    def test_host_commands_run_over_ssh(self):
        result = self.run_soak("--duration", "2s", "--interval", "1", "--host-ssh", "dk@mac-mini",
                               "--host-repo", "/Users/dk/remote repo")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        remote = [call[-1] for call in self.calls() if call[0] == "ssh"]
        self.assertTrue(all(call[:4] == ["ssh", "-o", "BatchMode=yes", "-o"] for call in self.calls()
                            if call[0] == "ssh"))
        self.assertIn("pgrep -x 'MacDesktop Host'", remote)
        self.assertIn("ps -o rss= -p 101", remote)
        self.assertIn("lsof -n -P -p 101", remote)
        self.assertTrue(any("com.dkeepersun.macdesktop.host" in command for command in remote))
        self.assertIn("xcrun swift '/Users/dk/remote repo/scripts/soak_input.swift' held", remote)
        self.assertFalse(any("Controller" in command or "macdesktop.controller" in command for command in remote))
        self.assertIn("主机：dk@mac-mini", self.summary())

    def test_weak_network_is_started_and_restored(self):
        result = self.run_soak("--duration", "2s", "--interval", "1", "--no-input", "--network", "wan-fair",
                               "--network-host-ip", "192.0.2.1", "--network-peer-ip", "192.0.2.2")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        script = str(REPO / "scripts/weak-network.sh")
        sudo = [call[1:] for call in self.calls() if call[0] == "sudo"]
        self.assertEqual(sudo[0], ["-v"])
        self.assertIn(["-n", script, "wan-fair", "192.0.2.1", "192.0.2.2"], sudo)
        self.assertEqual(sudo[-1], ["-n", script, "--restore"])
        self.assertIn("wan-fair active", (self.output / "network.log").read_text())
        self.assertIn("弱网：wan-fair", self.summary())

    def test_sudo_refusal_is_a_setup_failure(self):
        self.config["sudo_validate_exit"] = 1
        result = self.run_soak("--duration", "2s", "--interval", "1", "--network", "wan-good",
                               "--network-host-ip", "192.0.2.1", "--network-peer-ip", "192.0.2.2")
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertIn("sudo", result.stderr)
        self.assertEqual(len(self.rows()), 0)
        self.assertFalse(any("drive" in call for call in self.calls()))

    def test_interrupt_restores_network_and_writes_summary(self):
        (self.root / "config.json").write_text(json.dumps(self.config))
        environment = {key: value for key, value in self.environment.items() if key != "SOAK_FAKE_CLOCK"}
        with subprocess.Popen(
            ["bash", str(SOAK), "--output", str(self.output), "--duration", "1h", "--interval", "0.2",
             "--network", "lan-wifi", "--network-host-ip", "192.0.2.1", "--network-peer-ip", "192.0.2.2"],
            env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        ) as process:
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline and process.poll() is None:
                if (self.output / "samples.csv").exists() and len(self.rows()) >= 2:
                    break
                time.sleep(0.05)
            process.send_signal(signal.SIGINT)
            output, errors = process.communicate(timeout=60)
        self.assertEqual(process.returncode, 130, output + errors)
        self.assertIn("被中断", self.summary())
        self.assertTrue((self.root / "restored").exists())
        self.assertTrue((self.root / "drive-stopped").exists())
        self.assertIn("held", [call[3] for call in self.calls() if call[0] == "xcrun" and len(call) > 3])


if __name__ == "__main__":
    unittest.main()
