#!/usr/bin/env python3
"""长时间稳定性测试（DKS-273）的实现，由 scripts/soak.sh 调用，用法见 --help。

只用 Python 标准库。外部命令（ps、pgrep、lsof、log、ssh、sudo、xcrun）都按名字从 PATH 查找，
自测把假命令放在 PATH 最前面；环境变量 SOAK_FAKE_CLOCK=<起始 Unix 时间> 让等待只推进虚拟时钟，
SOAK_STATISTICS_FILE 替换控制端诊断检查点的路径。
真实运行不需要设置任何环境变量。
"""

from __future__ import annotations

import argparse
import csv
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import threading
import time
from collections import Counter
from datetime import datetime
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

REPO = Path(__file__).resolve().parents[1]
CONTROLLER_SUBSYSTEM = "com.dkeepersun.macdesktop.controller"
HOST_SUBSYSTEM = "com.dkeepersun.macdesktop.host"
STATISTICS_FILE = Path("Library/Caches") / CONTROLLER_SUBSYSTEM / "DiagnosticDebugLog/previous-run.json"
# 控制端每 60 秒写一次检查点；更旧的文件说明会话已结束或来自以前的运行，不再采用。
STATISTICS_MAX_AGE = 180
# 采样跨度不到这么长时，斜率受预热和抖动影响大，摘要里提醒一句（仍按阈值判定）。
NOISY_SLOPE_SPAN = 30 * 60
NETWORK_PROFILES = ("off", "lan-wifi", "wan-good", "wan-fair", "wan-poor")
EXIT_PASS, EXIT_FAIL, EXIT_USAGE, EXIT_SETUP, EXIT_INTERRUPTED = 0, 1, 2, 3, 130

CSV_COLUMNS = (
    "timestamp", "elapsed_s",
    "host_pid", "host_rss_mb", "host_threads", "host_fds",
    "controller_pid", "controller_rss_mb", "controller_threads", "controller_fds",
    "reconnect_triggers", "reconnect_reasons", "reconnect_recoveries", "reconnect_max_recovery_s",
    "controller_disconnects", "controller_disconnect_reasons", "host_disconnects", "host_disconnect_reasons",
    "input_rtt_avg_ms", "input_rtt_max_ms", "fps", "input_running",
)

RECONNECT = re.compile(r"Session reconnect reason=([^\s,;]+)")
RECOVERED = re.compile(r"Session reconnect recovered after=([0-9]+(?:[.,][0-9]+)?)s")
ENDED = re.compile(r"Session ended reason=([^\s,;]+)")
NUMBER = r"([0-9]+(?:[.,][0-9]+)?)"
STATISTIC_LABELS = {"fps": "帧率", "rtt_avg": "输入回显平均", "rtt_max": "输入回显最大"}

HELP = """\
在一台或两台 Mac 上做远程桌面的长时间稳定性测试（DKS-273）。

建立会话后，脚本在控制端会话窗口里持续发送模拟输入（小范围鼠标移动、单击、滚动、
打字母再按 Delete 删掉），每隔 --interval 秒记录一次：
  - 主机 App（MacDesktop Host）和控制端 App（MacDesktop Controller）的内存 RSS、线程数、打开的文件描述符数；
  - 统一日志里的自动重连（按原因）、重连成功和恢复用时、会话断开（按原因码）；
  - 控制端诊断检查点里的输入回显 RTT 平均值/最大值和帧率。
结束时检查主机上是否还有按着的键或鼠标按钮（卡键）。

两台 Mac（推荐；控制端 Mac 上运行脚本，主机是例如 Mac mini）：
  1. 主机 Mac：运行主机 App；打开“文本编辑”新建一个空白文档并放在最前，
     模拟输入打出的字母会让画面持续变化，每次打完都会删掉，文档不会越来越长。
  2. 控制端 Mac：运行控制端 App 建立会话，会话窗口放在最前，开启键盘捕获。
     运行期间不要动鼠标键盘，也不要把别的窗口切到前面。
  3. 在控制端 Mac 的“系统设置 > 隐私与安全性 > 辅助功能”里给运行本脚本的终端
     （终端、iTerm 等）打开权限，否则模拟输入发不出去。脚本只检查，不会弹出授权。
  4. 让控制端 Mac 能免密 ssh 到主机 Mac：在主机 Mac 的“系统设置 > 通用 > 共享”里
     打开“远程登录”，在控制端执行 ssh-copy-id user@mac-mini，并确认
     ssh user@mac-mini true 不再询问密码。主机 Mac 上要有同一份仓库（用于卡键检查），
     路径用 --host-repo 指定，并且装有 Xcode 或命令行工具（xcrun swift）。
  5. 在控制端 Mac 的仓库根目录运行：
       scripts/soak.sh --host-ssh user@mac-mini --host-repo /Users/user/mac_desktop
     主机侧的 ps、lsof、log show 和卡键检查都经 ssh 在主机 Mac 上执行。
     启动后把控制端会话窗口切回最前：模拟输入只在控制端窗口位于最前、且中心区域
     没被挡住时发送，否则暂停等待（见 input.log）。

单机（主机和控制端 App 都在本机，连本机 Go 信令服务）：
       scripts/soak.sh --duration 5m
  不给 --host-ssh 时两个 App 都在本机查找。单机时控制端窗口显示的是本机自己的画面，
  模拟输入会被主机注入回同一块屏幕，只适合冒烟跑；正式的长时间测试请用两台 Mac。

弱网（调用 scripts/weak-network.sh，需要 sudo，开始前会询问一次密码）：
       scripts/soak.sh --network wan-fair \\
           --network-host-ip 192.168.1.20 --network-peer-ip 192.168.1.10
  --network-host-ip 是 weak-network.sh 的 HOST_IP，即本机（运行 soak.sh 并施加弱网的
  这台 Mac）的 IP；--network-peer-ip 是对端 Mac 的 IP。结束、出错或 Ctrl+C 时都会执行
  sudo scripts/weak-network.sh --restore 还原；还原失败时会提示手动执行这条命令。
  运行期间不要开启其他依赖 PF 的工具。

输出（--output 目录，默认 .build/soak/<时间戳>/）：
  samples.csv   每次采样一行（列说明见下）。
  summary.txt   摘要，同时打印到标准输出。
  input.log     模拟输入辅助程序的输出；network.log  weak-network.sh 的输出。
CSV 列：timestamp 采样时间，elapsed_s 已运行秒数；host_/controller_ 前缀的 pid、rss_mb、
  threads、fds 是进程号、内存 MB、线程数、文件描述符数（进程不存在时留空）；
  reconnect_triggers/reconnect_reasons 本区间重连触发次数和原因（code:count;...），
  reconnect_recoveries/reconnect_max_recovery_s 本区间自动重连成功次数和最大恢复用时（秒），
  controller_/host_disconnects 和 _disconnect_reasons 本区间两端的断开次数和原因，
  input_rtt_avg_ms/input_rtt_max_ms 输入回显 RTT，fps 帧率（没有数据时留空），
  input_running 模拟输入是否还在运行（1/0，--no-input 时留空）。

阈值和退出码：
  0  PASS。
  1  FAIL：任一 App 的内存增长斜率（最小二乘，MB/小时）超过 --max-memory-slope
     （默认 50）；结束时主机上有按着的键或鼠标按钮；或者有 App 没找到、中途退出、
     崩溃或重启（进程号变化）。
     短跑（如 5m）也按同一阈值判定，但几 MB 的预热就能折算成几十 MB/小时：
     先建立会话、操作一两分钟再启动脚本；短跑 FAIL 时用长跑确认。
  2  参数错误。
  3  准备失败（例如拿不到 sudo、弱网没能开启）。
  被 Ctrl+C 中断时照样写出已采集的数据和摘要；结果不是 FAIL 时退出码为 130。
  本脚本不在 scripts/verify.sh 里运行。
"""


class UsageError(Exception):
    pass


class SetupError(Exception):
    pass


class Interrupted(Exception):
    pass


# ---------------------------------------------------------------- 参数


def parse_duration(text: str) -> float:
    """把 8h、5m、90s、1h30m、90 这类写法换成秒数。"""
    value = text.strip().lower()
    if re.fullmatch(r"[0-9]+(\.[0-9]+)?", value):
        seconds = float(value)
    else:
        match = re.fullmatch(r"(?:([0-9]+)h)?(?:([0-9]+)m)?(?:([0-9]+)s)?", value)
        if not value or not match:
            raise argparse.ArgumentTypeError(f"无法识别的时长：{text}（示例：8h、5m、90s、1h30m）")
        hours, minutes, secs = (int(group or 0) for group in match.groups())
        seconds = float(hours * 3600 + minutes * 60 + secs)
    if seconds <= 0:
        raise argparse.ArgumentTypeError(f"时长必须大于 0：{text}")
    return seconds


def positive_number(text: str) -> float:
    try:
        value = float(text)
    except ValueError:
        raise argparse.ArgumentTypeError(f"不是数字：{text}") from None
    if not value > 0:
        raise argparse.ArgumentTypeError(f"必须大于 0：{text}")
    return value


class ChineseParser(argparse.ArgumentParser):
    def error(self, message: str):
        self.print_usage(sys.stderr)
        raise UsageError(f"参数错误：{message}")


def build_parser() -> argparse.ArgumentParser:
    parser = ChineseParser(
        prog="scripts/soak.sh", add_help=False, description=HELP,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        usage="%(prog)s [--duration 8h] [--interval 60] [--host-ssh USER@HOST] [--network PROFILE ...] [其他参数]",
    )
    parser._optionals.title = "参数"
    parser.add_argument("-h", "--help", action="help", help="显示本帮助并退出")
    parser.add_argument("--duration", type=parse_duration, default=parse_duration("8h"), metavar="时长",
                        help="测试时长，例如 8h、5m、90s、1h30m（默认 8h）")
    parser.add_argument("--interval", type=positive_number, default=60.0, metavar="秒",
                        help="采样间隔秒数（默认 60）")
    parser.add_argument("--output", type=Path, metavar="目录",
                        help="输出目录（默认 .build/soak/<时间戳>/）")
    parser.add_argument("--host-ssh", metavar="USER@HOST",
                        help="主机 App 在另一台 Mac 上时，经这个 ssh 目标执行主机侧命令（需要免密）")
    parser.add_argument("--host-repo", metavar="路径",
                        help="主机 Mac 上仓库的路径，用于卡键检查（默认与本机仓库路径相同）")
    parser.add_argument("--host-process", default="MacDesktop Host", metavar="名字",
                        help="主机 App 进程名（默认 MacDesktop Host）")
    parser.add_argument("--controller-process", default="MacDesktop Controller", metavar="名字",
                        help="控制端 App 进程名（默认 MacDesktop Controller）")
    parser.add_argument("--network", default="off", choices=NETWORK_PROFILES, metavar="档位",
                        help="弱网档位：off（默认）、lan-wifi、wan-good、wan-fair、wan-poor")
    parser.add_argument("--network-host-ip", metavar="IP",
                        help="weak-network.sh 的 HOST_IP：本机（运行脚本、施加弱网的 Mac）的 IP")
    parser.add_argument("--network-peer-ip", metavar="IP", help="weak-network.sh 的 PEER_IP：对端 Mac 的 IP")
    parser.add_argument("--no-input", action="store_true", help="不发送模拟输入（只采样）")
    parser.add_argument("--max-memory-slope", type=positive_number, default=50.0, metavar="MB每小时",
                        help="内存增长斜率阈值，超过即 FAIL（默认 50 MB/小时）")
    return parser


def parse_arguments(argv: Sequence[str]) -> argparse.Namespace:
    arguments = build_parser().parse_args(argv)
    if arguments.network != "off" and not (arguments.network_host_ip and arguments.network_peer_ip):
        raise UsageError("参数错误：--network 不是 off 时必须同时给出 --network-host-ip 和 --network-peer-ip")
    if arguments.network == "off" and (arguments.network_host_ip or arguments.network_peer_ip):
        raise UsageError("参数错误：--network-host-ip/--network-peer-ip 只在 --network 不是 off 时使用")
    if arguments.host_ssh is not None and not arguments.host_ssh.strip():
        raise UsageError("参数错误：--host-ssh 不能为空")
    return arguments


# ---------------------------------------------------------------- 外部命令


class Clock:
    def __init__(self, fake_start: Optional[float] = None):
        self.fake = fake_start

    def now(self) -> float:
        return self.fake if self.fake is not None else time.time()

    def sleep(self, seconds: float):
        if seconds <= 0:
            return
        if self.fake is not None:
            self.fake += seconds
        else:
            time.sleep(seconds)


def run(command: Sequence[str], timeout: float = 120) -> Tuple[Optional[int], str]:
    """运行命令并返回（退出码，标准输出）；命令不存在或超时时退出码为 None。"""
    try:
        result = subprocess.run(
            list(command), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, encoding="utf-8", errors="replace", timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None, ""
    return result.returncode, result.stdout


class Side:
    """主机或控制端：在本机执行，或给了 ssh 目标时经 ssh 在那台 Mac 上执行。"""

    def __init__(self, label: str, process: str, ssh: Optional[str] = None):
        self.label, self.process, self.ssh = label, process, ssh

    def command(self, arguments: Sequence[str]) -> List[str]:
        if not self.ssh:
            return list(arguments)
        return ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", self.ssh, shlex.join(arguments)]

    def run(self, arguments: Sequence[str], timeout: float = 120) -> Tuple[Optional[int], str]:
        return run(self.command(arguments), timeout)


def count_lines_after_header(output: str) -> Optional[int]:
    lines = [line for line in output.splitlines() if line.strip()]
    return len(lines) - 1 if len(lines) >= 2 else None


def process_metrics(side: Side) -> Dict[str, Optional[float]]:
    """读一个 App 的进程号、RSS（MB）、线程数和打开的文件描述符数；进程不存在时都是 None。"""
    metrics: Dict[str, Optional[float]] = {"pid": None, "rss_mb": None, "threads": None, "fds": None, "pids": 0}
    _, output = side.run(["pgrep", "-x", side.process], timeout=30)
    pids = [line.strip() for line in output.splitlines() if line.strip().isdigit()]
    if not pids:
        return metrics
    pid = pids[0]
    metrics["pid"], metrics["pids"] = int(pid), len(pids)
    code, output = side.run(["ps", "-o", "rss=", "-p", pid], timeout=30)
    fields = output.split()
    if code == 0 and fields and fields[0].isdigit():
        metrics["rss_mb"] = int(fields[0]) / 1024
    code, output = side.run(["ps", "-M", "-p", pid], timeout=30)
    if code == 0:
        metrics["threads"] = count_lines_after_header(output)
    # lsof 遇到个别无法读取的描述符时会以 1 退出但仍列出其余的，所以只看输出。
    _, output = side.run(["lsof", "-n", "-P", "-p", pid], timeout=60)
    metrics["fds"] = count_lines_after_header(output)
    return metrics


def parse_log_timestamp(value: object) -> Optional[float]:
    if not isinstance(value, str):
        return None
    for pattern in ("%Y-%m-%d %H:%M:%S.%f%z", "%Y-%m-%d %H:%M:%S%z"):
        try:
            return datetime.strptime(value, pattern).timestamp()
        except ValueError:
            continue
    return None


class LogReader:
    """每次只返回上次读取之后的新日志消息（eventMessage）。"""

    OVERLAP = 2.0

    def __init__(self, side: Side, subsystem: str, start: float):
        # 只读这个 App 进程的日志：同一子系统也会出现在 swift test 等进程里。
        self.side, self.subsystem, self.start = side, subsystem, start
        self.since = start
        self.seen: set = set()
        self.failures = 0

    def read(self, now: float) -> List[str]:
        since = datetime.fromtimestamp(min(self.since, now) - self.OVERLAP).strftime("%Y-%m-%d %H:%M:%S")
        code, output = self.side.run([
            "log", "show", "--style", "ndjson", "--info",
            "--predicate", f'subsystem == "{self.subsystem}" AND process == "{self.side.process}"', "--start", since,
        ], timeout=300)
        if code != 0:
            # 失败时保留起点，下次把这段时间一起读回来。
            self.failures += 1
            return []
        self.since = now
        messages, seen = [], set()
        for line in output.splitlines():
            try:
                entry = json.loads(line)
            except ValueError:
                continue
            if not isinstance(entry, dict) or not isinstance(entry.get("eventMessage"), str):
                continue
            key = (entry.get("timestamp"), entry.get("machTimestamp"), entry.get("processID"),
                   entry.get("eventMessage"))
            seen.add(key)
            if key in self.seen:
                continue
            stamp = parse_log_timestamp(entry.get("timestamp"))
            if stamp is not None and stamp < self.start:
                continue
            messages.append(entry["eventMessage"])
        self.seen = seen
        return messages


def parse_number(text: str) -> float:
    return float(text.replace(",", "."))


def interval_events(controller_messages: Sequence[str], host_messages: Sequence[str]) -> dict:
    reconnects: Counter = Counter()
    recoveries: List[float] = []
    controller_ended: Counter = Counter()
    host_ended: Counter = Counter()
    for message in controller_messages:
        if match := RECOVERED.search(message):
            recoveries.append(parse_number(match.group(1)))
        elif match := RECONNECT.search(message):
            reconnects[match.group(1)] += 1
        if match := ENDED.search(message):
            controller_ended[match.group(1)] += 1
    for message in host_messages:
        if match := ENDED.search(message):
            host_ended[match.group(1)] += 1
    return {"reconnects": reconnects, "recoveries": recoveries,
            "controller_ended": controller_ended, "host_ended": host_ended}


def parse_statistics(text: str) -> Dict[str, Optional[float]]:
    """从控制端会话统计文本里取帧率和输入回显 RTT；值是“—”或缺行时为 None。"""
    values: Dict[str, Optional[float]] = dict.fromkeys(STATISTIC_LABELS)
    for line in text.splitlines():
        line = line.strip()
        for key, label in STATISTIC_LABELS.items():
            if match := re.match(rf"{label}[：:]\s*{NUMBER}", line):
                values[key] = parse_number(match.group(1))
    return values


def read_statistics(path: Path, now: float) -> Dict[str, Optional[float]]:
    empty: Dict[str, Optional[float]] = dict.fromkeys(STATISTIC_LABELS)
    try:
        if now - path.stat().st_mtime > STATISTICS_MAX_AGE:
            return empty
        document = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return empty
    text = document.get("sessionStatistics") if isinstance(document, dict) else None
    return parse_statistics(text) if isinstance(text, str) else empty


# ---------------------------------------------------------------- 模拟输入、弱网、卡键


class InputDriver:
    def __init__(self, seconds: float, owner: str, log_path: Path):
        self.seconds, self.owner, self.log_path = seconds, owner, log_path
        self.process: Optional[subprocess.Popen] = None
        self.log_file = None
        self.early_exit: Optional[int] = None

    def start(self):
        self.log_file = open(self.log_path, "w", encoding="utf-8")
        command = ["xcrun", "swift", str(REPO / "scripts/soak_input.swift"), "drive",
                   "--seconds", str(int(self.seconds) + 1), "--owner", self.owner]
        try:
            # 单独的进程组，结束时连同 swift 解释器一起停掉。
            self.process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=self.log_file,
                                            stderr=subprocess.STDOUT, start_new_session=True)
        except OSError as error:
            self.log_file.close()
            raise SetupError(f"无法启动模拟输入：{error}") from None

    def running(self) -> bool:
        if self.process is None:
            return False
        code = self.process.poll()
        if code is not None and self.early_exit is None:
            self.early_exit = code
        return code is None

    def stop(self):
        if self.process is None:
            return
        if self.running():
            for sig, wait in ((signal.SIGTERM, 10), (signal.SIGKILL, 5)):
                try:
                    os.killpg(self.process.pid, sig)
                except (ProcessLookupError, PermissionError):
                    pass
                try:
                    self.process.wait(timeout=wait)
                    break
                except subprocess.TimeoutExpired:
                    continue
        self.log_file.close()


class WeakNetwork:
    def __init__(self, profile: str, host_ip: str, peer_ip: str, log_path: Path):
        self.profile, self.host_ip, self.peer_ip = profile, host_ip, peer_ip
        self.log_path = log_path
        self.script = str(REPO / "scripts/weak-network.sh")
        self.process: Optional[subprocess.Popen] = None
        self.active = threading.Event()
        self.stop_keepalive = threading.Event()

    def start(self):
        # 先在前台验证 sudo（可能询问密码），之后都用 -n，不再和采样输出抢终端。
        if subprocess.run(["sudo", "-v"]).returncode != 0:
            raise SetupError("无法获得 sudo 权限，弱网没有开启")
        self.process = subprocess.Popen(
            ["sudo", "-n", self.script, self.profile, self.host_ip, self.peer_ip],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, encoding="utf-8", errors="replace",
        )
        threading.Thread(target=self._drain, daemon=True).start()
        threading.Thread(target=self._keep_sudo_alive, daemon=True).start()
        deadline = time.monotonic() + 30
        while not self.active.is_set() and self.process.poll() is None and time.monotonic() < deadline:
            time.sleep(0.05)
        if not self.active.is_set():
            self.stop()
            raise SetupError(f"弱网没有开启，见 {self.log_path}")

    def _drain(self):
        assert self.process is not None and self.process.stdout is not None
        with open(self.log_path, "w", encoding="utf-8") as log:
            for line in self.process.stdout:
                log.write(line)
                log.flush()
                if " active " in line:
                    self.active.set()

    def _keep_sudo_alive(self):
        # 长跑时 sudo 凭据会过期，定时刷新，保证结束时能免密执行 --restore。
        while not self.stop_keepalive.wait(60):
            subprocess.run(["sudo", "-n", "-v"], stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def stop(self) -> Optional[str]:
        """还原网络；失败时返回给用户看的提示。"""
        self.stop_keepalive.set()
        if self.process is None:
            return None
        code, _ = run(["sudo", "-n", self.script, "--restore"], timeout=60)
        try:
            self.process.wait(timeout=15)
        except subprocess.TimeoutExpired:
            code = code or 1
        if code != 0:
            return f"弱网可能没有还原，请手动执行：sudo {self.script} --restore"
        return None


def held_inputs(side: Side, repo: str) -> Tuple[bool, List[str]]:
    """返回（检查是否成功，按着的键和按钮）。"""
    code, output = side.run(["xcrun", "swift", f"{repo}/scripts/soak_input.swift", "held"], timeout=600)
    if code != 0:
        return False, []
    return True, [line.strip() for line in output.splitlines() if line.strip()]


# ---------------------------------------------------------------- 采样与摘要


def format_reasons(counter: Counter) -> str:
    return ";".join(f"{code}:{count}" for code, count in sorted(counter.items()))


def format_value(value: Optional[float], digits: int = 1) -> str:
    if value is None:
        return ""
    if float(value).is_integer() and digits == 0:
        return str(int(value))
    return f"{value:.{digits}f}"


def build_row(timestamp: float, elapsed: float, host: dict, controller: dict, events: dict,
              statistics: dict, input_running: Optional[bool]) -> dict:
    recoveries = events["recoveries"]
    return {
        "timestamp": datetime.fromtimestamp(timestamp).strftime("%Y-%m-%d %H:%M:%S"),
        "elapsed_s": format_value(elapsed),
        "host_pid": format_value(host["pid"], 0),
        "host_rss_mb": format_value(host["rss_mb"]),
        "host_threads": format_value(host["threads"], 0),
        "host_fds": format_value(host["fds"], 0),
        "controller_pid": format_value(controller["pid"], 0),
        "controller_rss_mb": format_value(controller["rss_mb"]),
        "controller_threads": format_value(controller["threads"], 0),
        "controller_fds": format_value(controller["fds"], 0),
        "reconnect_triggers": str(sum(events["reconnects"].values())),
        "reconnect_reasons": format_reasons(events["reconnects"]),
        "reconnect_recoveries": str(len(recoveries)),
        "reconnect_max_recovery_s": format_value(max(recoveries)) if recoveries else "",
        "controller_disconnects": str(sum(events["controller_ended"].values())),
        "controller_disconnect_reasons": format_reasons(events["controller_ended"]),
        "host_disconnects": str(sum(events["host_ended"].values())),
        "host_disconnect_reasons": format_reasons(events["host_ended"]),
        "input_rtt_avg_ms": format_value(statistics["rtt_avg"]),
        "input_rtt_max_ms": format_value(statistics["rtt_max"]),
        "fps": format_value(statistics["fps"]),
        "input_running": "" if input_running is None else ("1" if input_running else "0"),
    }


def linear_slope(points: Sequence[Tuple[float, float]]) -> Optional[float]:
    """最小二乘直线的斜率；少于 2 个点或横坐标都相同时返回 None。"""
    if len(points) < 2:
        return None
    mean_x = sum(x for x, _ in points) / len(points)
    mean_y = sum(y for _, y in points) / len(points)
    denominator = sum((x - mean_x) ** 2 for x, _ in points)
    if denominator == 0:
        return None
    return sum((x - mean_x) * (y - mean_y) for x, y in points) / denominator


def format_duration(seconds: float) -> str:
    seconds = int(round(seconds))
    hours, rest = divmod(seconds, 3600)
    minutes, secs = divmod(rest, 60)
    parts = []
    if hours:
        parts.append(f"{hours} 小时")
    if hours or minutes:
        parts.append(f"{minutes} 分")
    parts.append(f"{secs} 秒")
    return " ".join(parts)


def numbers(rows: Sequence[dict], column: str) -> List[Tuple[float, float]]:
    return [(float(row["elapsed_s"]), float(row[column])) for row in rows if row.get(column)]


def parse_reasons(text: str) -> Counter:
    counter: Counter = Counter()
    for item in filter(None, text.split(";")):
        code, _, count = item.rpartition(":")
        counter[code] += int(count)
    return counter


def describe_counter(counter: Counter) -> str:
    return "、".join(f"{code}×{count}" for code, count in counter.most_common()) or "无"


def summarize(rows: Sequence[dict], info: dict) -> Tuple[str, List[str]]:
    """生成摘要文本，返回（文本，FAIL 原因列表）。"""
    lines = ["远程桌面长时间稳定性测试摘要（DKS-273）"]
    duration = float(rows[-1]["elapsed_s"]) if rows else 0.0
    interrupted = "（被中断）" if info.get("interrupted") else ""
    lines.append(f"开始：{info['started']}　时长：{format_duration(duration)}{interrupted}"
                 f"（计划 {format_duration(info['planned'])}）　样本数：{len(rows)}　间隔：{info['interval']:g} 秒")
    lines.append(f"主机：{info['host_location']}　弱网：{info['network']}　模拟输入：{info['input']}")
    failures: List[str] = []
    warnings: List[str] = list(info.get("warnings", []))
    threshold = info["max_memory_slope"]

    lines.append("")
    lines.append("内存（RSS）")
    for prefix, name in (("host", f"主机 {info['host_process']}"), ("controller", f"控制端 {info['controller_process']}")):
        points = numbers(rows, f"{prefix}_rss_mb")
        missing = sum(1 for row in rows if not row.get(f"{prefix}_pid"))
        pids = {row[f"{prefix}_pid"] for row in rows if row.get(f"{prefix}_pid")}
        # App 退出、崩溃或重启正是长跑要抓的问题，不只是提示。
        if not pids:
            failures.append(f"{name} 一直没有找到进程，请先启动 App 并建立会话")
        elif missing:
            failures.append(f"{name} 在 {missing}/{len(rows)} 个样本里没有找到进程，App 可能退出或崩溃过")
        if len(pids) > 1:
            failures.append(f"{name} 运行期间进程号变化（{', '.join(sorted(pids))}），App 重启过")
        if not points:
            lines.append(f"  {name}：没有数据")
            continue
        slope = linear_slope([(x / 3600, y) for x, y in points])
        span = points[-1][0] - points[0][0]
        if slope is None:
            slope_text = "样本不足 2 个，无法计算斜率"
        elif span < NOISY_SLOPE_SPAN:
            slope_text = f"斜率 {slope:+.1f} MB/小时（采样不足 {NOISY_SLOPE_SPAN // 60} 分钟，受预热影响大）"
        else:
            slope_text = f"斜率 {slope:+.1f} MB/小时"
        lines.append(f"  {name}：起 {points[0][1]:.1f} MB → 止 {points[-1][1]:.1f} MB，{slope_text}")
        if slope is not None and slope > threshold:
            failures.append(f"{name} 内存每小时增长 {slope:.1f} MB，超过 {threshold:g} MB")
    for title, column in (("线程数", "threads"), ("文件描述符数", "fds")):
        parts = []
        for prefix, name in (("host", "主机"), ("controller", "控制端")):
            points = numbers(rows, f"{prefix}_{column}")
            parts.append(f"{name} {points[0][1]:.0f} → {points[-1][1]:.0f}" if points else f"{name} 没有数据")
        lines.append(f"{title}：" + "，".join(parts))

    reconnects = sum((parse_reasons(row["reconnect_reasons"]) for row in rows), Counter())
    recoveries = info.get("recoveries", [])
    lines.append("")
    lines.append(f"自动重连：触发 {sum(reconnects.values())} 次（{describe_counter(reconnects)}）")
    if recoveries:
        lines.append(f"  成功 {len(recoveries)} 次，恢复用时 平均 {sum(recoveries) / len(recoveries):.1f} 秒，"
                     f"最大 {max(recoveries):.1f} 秒")
    else:
        lines.append("  成功 0 次")
    for prefix, name in (("controller", "控制端"), ("host", "主机")):
        ended = sum((parse_reasons(row[f"{prefix}_disconnect_reasons"]) for row in rows), Counter())
        lines.append(f"断开（{name}）：{sum(ended.values())} 次（{describe_counter(ended)}）")
    for side, failures_count in info.get("log_failures", {}).items():
        if failures_count:
            warnings.append(f"{side}统一日志读取失败 {failures_count} 次，重连和断开计数可能不全")

    averages = [y for _, y in numbers(rows, "input_rtt_avg_ms")]
    maxima = [y for _, y in numbers(rows, "input_rtt_max_ms")]
    rates = [y for _, y in numbers(rows, "fps")]
    lines.append("")
    if averages or maxima:
        average = f"{sum(averages) / len(averages):.1f} ms" if averages else "—"
        maximum = f"{max(maxima):.1f} ms" if maxima else "—"
        lines.append(f"输入回显 RTT：平均 {average}，最大 {maximum}")
    else:
        lines.append("输入回显 RTT：没有数据")
    if rates:
        lines.append(f"帧率：平均 {sum(rates) / len(rates):.1f} fps，最低 {min(rates):.1f} fps")
    else:
        lines.append("帧率：没有数据")
    if not (averages or maxima or rates):
        warnings.append("没有读到控制端会话统计（文件缺失、过期或值为“—”）")

    held = info.get("held")
    if held is None:
        lines.append("卡键：没有检查成功")
        warnings.append("卡键检查失败（xcrun swift soak_input.swift held 没有正常退出）")
    elif held:
        lines.append(f"卡键：有（{', '.join(held)}）")
        failures.append(f"结束时主机上仍按着：{', '.join(held)}")
    else:
        lines.append("卡键：无")

    if warnings:
        lines.append("")
        lines.extend(f"注意：{warning}" for warning in warnings)
    lines.append("")
    lines.append("FAIL：" + "；".join(failures) if failures else "PASS")
    return "\n".join(lines) + "\n", failures


# ---------------------------------------------------------------- 主流程


def raise_interrupt(signum, frame):
    raise Interrupted()


def soak(arguments: argparse.Namespace, clock: Clock) -> int:
    started = clock.now()
    output = arguments.output or REPO / ".build/soak" / datetime.fromtimestamp(started).strftime("%Y%m%d-%H%M%S")
    output.mkdir(parents=True, exist_ok=True)
    host = Side("主机", arguments.host_process, arguments.host_ssh)
    controller = Side("控制端", arguments.controller_process)
    host_repo = arguments.host_repo or str(REPO)
    statistics_path = Path(os.environ.get("SOAK_STATISTICS_FILE") or Path.home() / STATISTICS_FILE)
    readers = {"控制端": LogReader(controller, CONTROLLER_SUBSYSTEM, started),
               "主机": LogReader(host, HOST_SUBSYSTEM, started)}
    rows: List[dict] = []
    recoveries: List[float] = []
    warnings: List[str] = []
    driver: Optional[InputDriver] = None
    network: Optional[WeakNetwork] = None
    interrupted = False
    held: Optional[List[str]] = None

    print(f"输出目录：{output}", flush=True)
    with open(output / "samples.csv", "w", newline="", encoding="utf-8") as samples:
        writer = csv.DictWriter(samples, fieldnames=CSV_COLUMNS)
        writer.writeheader()
        samples.flush()
        try:
            if arguments.network != "off":
                network = WeakNetwork(arguments.network, arguments.network_host_ip, arguments.network_peer_ip,
                                      output / "network.log")
                network.start()
            if not arguments.no_input:
                driver = InputDriver(arguments.duration, arguments.controller_process, output / "input.log")
                driver.start()
            end = started + arguments.duration
            next_sample = started
            while True:
                now = clock.now()
                events = interval_events(readers["控制端"].read(now), readers["主机"].read(now))
                recoveries.extend(events["recoveries"])
                row = build_row(now, now - started, process_metrics(host), process_metrics(controller), events,
                                read_statistics(statistics_path, now),
                                None if driver is None else driver.running())
                writer.writerow(row)
                samples.flush()
                rows.append(row)
                print(f"[{row['timestamp']}] 已运行 {format_duration(now - started)}　"
                      f"主机 RSS {row['host_rss_mb'] or '—'} MB　控制端 RSS {row['controller_rss_mb'] or '—'} MB　"
                      f"重连 {row['reconnect_triggers']}　断开 {row['controller_disconnects']}/{row['host_disconnects']}",
                      flush=True)
                if now >= end:
                    break
                next_sample = max(next_sample + arguments.interval, now)
                clock.sleep(min(next_sample, end) - clock.now())
        except (KeyboardInterrupt, Interrupted):
            interrupted = True
            print("\n收到中断，正在收尾…", flush=True)
        finally:
            signal.signal(signal.SIGINT, signal.SIG_IGN)
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            if driver is not None:
                driver.stop()
                if driver.early_exit not in (None, 0):
                    warnings.append(f"模拟输入提前退出（退出码 {driver.early_exit}），见 {driver.log_path}")
            if network is not None:
                problem = network.stop()
                if problem:
                    warnings.append(problem)
                    print(problem, file=sys.stderr, flush=True)

    if rows:
        # 给最后的抬起事件留出经网络到达主机的时间。
        clock.sleep(3)
        checked, pressed = held_inputs(host, host_repo)
        held = pressed if checked else None
    info = {
        "started": datetime.fromtimestamp(started).strftime("%Y-%m-%d %H:%M:%S"),
        "planned": arguments.duration, "interval": arguments.interval, "interrupted": interrupted,
        "host_location": arguments.host_ssh or "本机", "network": arguments.network,
        "input": "关闭" if arguments.no_input else "开启",
        "host_process": arguments.host_process, "controller_process": arguments.controller_process,
        "max_memory_slope": arguments.max_memory_slope, "recoveries": recoveries, "held": held,
        "warnings": warnings, "log_failures": {side: reader.failures for side, reader in readers.items()},
    }
    text, failures = summarize(rows, info)
    (output / "summary.txt").write_text(text, encoding="utf-8")
    print()
    print(text, end="", flush=True)
    if failures:
        return EXIT_FAIL
    return EXIT_INTERRUPTED if interrupted else EXIT_PASS


def main(argv: Optional[Sequence[str]] = None) -> int:
    try:
        arguments = parse_arguments(sys.argv[1:] if argv is None else argv)
    except UsageError as error:
        print(error, file=sys.stderr)
        return EXIT_USAGE
    fake = os.environ.get("SOAK_FAKE_CLOCK")
    clock = Clock(float(fake) if fake else None)
    signal.signal(signal.SIGTERM, raise_interrupt)
    signal.signal(signal.SIGHUP, raise_interrupt)
    try:
        return soak(arguments, clock)
    except SetupError as error:
        print(f"准备失败：{error}", file=sys.stderr)
        return EXIT_SETUP


if __name__ == "__main__":
    sys.exit(main())
