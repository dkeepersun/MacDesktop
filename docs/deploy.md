# 首尔 EC2 部署 Go 服务和 coturn

## 前提

- H1 确认 `gamehub.systems` 的 A 记录已公开解析到 EC2 公网 IPv4 `15.165.83.13`，并准备支持 DNS-01 的 DNS 服务商。若使用 Cloudflare，将这条记录设为「仅 DNS」，让设备直接连接 EC2。[H1（DKS-153）](https://linear.app/dksun/issue/DKS-153)
- [H2（DKS-154）](https://linear.app/dksun/issue/DKS-154) 确认 Amazon Linux 2023 实例、公网 IP、实例私网 IPv4 和下表的安全组放行。若机器还有防火墙规则，由 H2 确认同一组端口的可达性。

| 入站端口 | 用途 |
| --- | --- |
| 9443/TCP | Go 服务的管理台和 WSS 信令 |
| 3478/UDP、3478/TCP | STUN 与 TURN |
| 5349/TCP | TURN over TLS |
| 61000–61099/UDP | coturn 按需分配的中继端口 |

`9443` 避开 xray 的 `443/TCP` 和 `8443/TCP`。OpenVPN 继续使用 `1194/UDP`。`80/TCP` 未开放，`443/TCP` 已由 xray 使用，因此使用 DNS-01，通过 DNS TXT 记录验证域名。Go 服务的默认公开地址为 `https://gamehub.systems:9443`。coturn 以 EC2 网卡私网 IPv4 绑定监听和中继地址，并将弹性公网 IPv4 通告给设备。

SSH 的 `22/TCP` 对公网开放。建议关闭 SSH 密码登录，只允许密钥登录。如果 root 密码已泄露，立即更换。SSH 设置由机主管理。

在 EC2 上准备已合入访问密钥门禁、TURN 凭证签发和 TLS 热加载的仓库版本。从该版本的仓库根目录执行部署命令。

## 准备二进制

t3.medium 使用 `x86_64`。在有 Go 1.24 或更新版本的机器上构建，将生成的 `.cache/deploy/mac-desktop` 放到 EC2 仓库根目录下的同一路径。也可以在 EC2 上直接构建。

```bash
mkdir -p .cache/deploy
(
    cd server
    CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o ../.cache/deploy/mac-desktop .
)
```

在 EC2 上安装构建依赖，从固定版本构建 coturn。只构建需要的程序，安装脚本随后把 `turnserver` 放进 Mac Desktop 专用目录。coturn 编译时须找到 `libsystemd`，以便通知 systemd 服务已就绪。

```bash
sudo dnf install -y gcc make pkgconf-pkg-config openssl openssl-devel \
  libevent-devel sqlite-devel systemd-devel ca-certificates
mkdir -p .cache/deploy
(
    set -euo pipefail
    cd .cache/deploy
    curl -fsSLo coturn-4.19.2.tar.gz \
      https://codeload.github.com/coturn/coturn/tar.gz/refs/tags/4.19.2
    printf '%s  %s\n' 2c80e4dffd0eb410951ba469f5cf8bd9b4a0658afc72d816f5c519c0c988d75c coturn-4.19.2.tar.gz \
      | sha256sum -c -
    tar -xzf coturn-4.19.2.tar.gz
    cd coturn-4.19.2
    pkg-config --exists --print-errors libsystemd
    TURN_NO_PROMETHEUS=1 ./configure
    make -j2 bin/turnserver bin/turnutils_uclient bin/turnutils_peer
)
```

使用 [lego v5](https://github.com/go-acme/lego/releases/tag/v5.7.0)，它提供独立的二进制、支持 Cloudflare 和 Route 53 等多家 DNS 服务商，并用同一条 `run` 命令完成首签和续期。这里使用其默认的完整证书链，定时任务统一交由 systemd。

继续在 EC2 的仓库根目录运行。

```bash
(
    set -euo pipefail
    cd .cache/deploy
    curl -fsSLo lego_v5.7.0_linux_amd64.tar.gz \
      https://github.com/go-acme/lego/releases/download/v5.7.0/lego_v5.7.0_linux_amd64.tar.gz
    printf '%s  %s\n' ffc7f0d75810a70affffb10fc20a8db4d6dd4917f8f88cda9b54fb08c82a1967 lego_v5.7.0_linux_amd64.tar.gz \
      | sha256sum -c -
    tar -xzf lego_v5.7.0_linux_amd64.tar.gz lego
)
```

## 创建本机配置并安装

首次部署时，以 root 创建文件并编辑。升级时保留已有文件。

```bash
sudo install -d -m 0755 /etc/mac-desktop
sudo install -m 0600 deploy/env.example /etc/mac-desktop/deploy.env
sudo install -m 0600 /dev/null /etc/mac-desktop/acme.env
sudoedit /etc/mac-desktop/deploy.env /etc/mac-desktop/acme.env
```

- `deploy.env` 使用无引号、无空格的 `KEY=value`。在私密终端分别运行两次 `openssl rand -hex 32`，把结果填入 `MAC_DESKTOP_ACCESS_KEY` 和 `TURN_SHARED_SECRET`。安装脚本从同一个文件生成 coturn 的 `static-auth-secret`。示例已填好 `TURN_REALM`、`TURN_URLS` 和 `TURN_PUBLIC_IP`。用 H2 确认的 EC2 网卡私网 IPv4 替换 `TURN_PRIVATE_IP`，安装脚本会生成 `external-ip=15.165.83.13/<私网 IPv4>`。保留示例中的证书路径。若 H2 选用了其他 Go HTTPS 端口，同步修改 `MAC_DESKTOP_PORT`、安全组和下文的访问地址。
- `acme.env` 使用 systemd `EnvironmentFile` 语法。填写 ACME 注册邮箱、DNS 服务商代号和该服务商要求的凭证变量。Cloudflare 示例中的 token 仅授权 H1 域名所在区域，需具备 Zone Read 和 DNS Edit。若 H1 使用其他服务商，按 [lego DNS 提供商文档](https://go-acme.github.io/lego/dns/) 替换服务商代号及对应变量。

```dotenv
ACME_EMAIL=owner@example.invalid
ACME_DNS_PROVIDER=cloudflare
CLOUDFLARE_DNS_API_TOKEN=<在EC2本机填入实际token>
```

密钥、DNS 凭证、ACME 账户与证书私钥保存在 EC2 的本机配置和状态目录里。配置文件归 root 所有，权限为 `0600`。coturn 的渲染配置仅 root 与 coturn 服务账号可读，两个服务账号通过 `mac-desktop-tls` 组读取发布后的证书和私钥。

在仓库根目录先查看 dry-run，然后执行安装。

```bash
bash deploy/install.sh --dry-run
sudo bash deploy/install.sh \
  .cache/deploy/mac-desktop \
  .cache/deploy/coturn-4.19.2/bin/turnserver \
  .cache/deploy/lego \
  /etc/mac-desktop/deploy.env
```

安装脚本先检查端口。若发现其他进程占用，脚本报告端口、协议及 `ss` 的进程信息并退出。重复运行允许 Mac Desktop 当前服务占用自己的端口。安装完成时，Go 服务和本部署的 coturn 会重启并设为开机自启，现有会话会断开。当前版本的设备和会话状态保存在内存里，服务重启后在线设备会重新登记。

`MAC_DESKTOP_DATA_DIR` 预留给 Go 服务的设备登记持久化，默认且在本部署中使用 `/var/lib/mac-desktop`。systemd 创建此目录，权限为 `0700`，并以 `mac-desktop` 服务账号检查目录可写后启动 Go 服务。设备记录的读取与保存由 [DKS-197](https://linear.app/dksun/issue/DKS-197) 实现。

## 验证管理台、TURN 和续期

先在 EC2 查看服务和定时器。

```bash
systemctl status mac-desktop.service mac-desktop-turn.service --no-pager
systemctl list-timers mac-desktop-certificate.timer
sudo journalctl -u mac-desktop.service -u mac-desktop-turn.service \
  -u mac-desktop-certificate.service -n 80 --no-pager
```

从 EC2 以外的网络访问管理台。第一条 `curl` 应返回 HTTP `401` 和 `WWW-Authenticate: Basic`。第二条会提示输入密码，输入 `MAC_DESKTOP_ACCESS_KEY` 后应返回 HTTP `200` 和带有「管理台」的 HTML。浏览器也可用任意用户名和同一把访问密钥登录。

```bash
domain=gamehub.systems
curl -sS -D - -o /dev/null "https://$domain:9443/"
curl -fsS --user operator "https://$domain:9443/" | grep '<title>管理台'
```

在 EC2 上生成一组有效期 10 分钟的测试凭证。用户名采用「过期时间戳:标识」，密码采用 Base64 编码的 HMAC-SHA1，与 Go 服务签发的 TURN 凭证格式一致。把生成的两行用于外网测试。

```bash
sudo python3 - <<'PY'
from base64 import b64encode
from pathlib import Path
import hmac
import time

config = dict(line.split("=", 1) for line in
              Path("/etc/mac-desktop/server.env").read_text().splitlines())
username = f"{int(time.time()) + 600}:smoke-test"
password = b64encode(hmac.digest(config["TURN_SHARED_SECRET"].encode(),
                                 username.encode(), "sha1")).decode()
print(username)
print(password)
PY
```

在受控的外网测试机上运行 `turnutils_peer -L 0.0.0.0 -p 3480`，保证它的公网 IPv4 可以接收来自 EC2 的 UDP 3480。用测试机的公网 IPv4 作为 `peer_ip`，可从同一台测试机另开终端运行以下命令。这样测试会经过实际的公网中继端口。

```bash
domain=gamehub.systems
peer_ip=198.51.100.20
read -r -p 'TURN 测试用户名: ' turn_user
read -r -s -p 'TURN 测试密码: ' turn_password
printf '\n'
turnutils_uclient -c -n 10 -e "$peer_ip" -r 3480 -p 3478 \
  -u "$turn_user" -w "$turn_password" "$domain"
turnutils_uclient -c -n 10 -e "$peer_ip" -r 3480 -t -p 3478 \
  -u "$turn_user" -w "$turn_password" "$domain"
turnutils_uclient -c -n 10 -e "$peer_ip" -r 3480 -t -S -p 5349 \
  -u "$turn_user" -w "$turn_password" "$domain"
unset turn_user turn_password
openssl s_client -brief -verify_return_error -verify_hostname "$domain" \
  -connect "$domain:5349" -servername "$domain" </dev/null
```

三个 TURN 命令应分配中继地址并收到回包，汇总应显示发送和接收包数相同。TLS 检查应验证域名和证书链成功。测试结束后停止 `turnutils_peer`。

每日定时器以随机延迟运行，关机错过的任务在下次开机后补跑。lego 首次签发或续期成功后，钩子验证证书链、域名和密钥，成对切换 `/etc/mac-desktop/tls/current`。续期失败时继续使用先前发布的证书。Go 服务在新握手时热加载，已有 WSS 会话继续运行。证书变更时，systemd 向 coturn 发送 `SIGUSR2` 更新 TLS 上下文，已有中继分配继续工作。若发送信号失败，钩子恢复上一个证书对并返回错误，定时任务会重试发布。

```bash
sudo systemctl start mac-desktop-certificate.service
sudo journalctl -u mac-desktop-certificate.service -n 40 --no-pager
sudo openssl x509 -in /etc/mac-desktop/tls/current/fullchain.pem -noout -serial -dates
```

命令会检查续期是否到期。验证实际续期时，保持一条经 TURN 中继的会话，并记录两个服务的 `MainPID`。续期后确认会话连续、两个 PID 均保持一致。使用 `openssl s_client -connect "$domain:5349" -servername "$domain" </dev/null | openssl x509 -noout -serial` 查看 coturn 对新握手返回的证书序列号，再用端口 `9443` 验证 Go 服务。两者应与发布文件里的序列号一致。H3 记录部署和管理台结果，H4 记录跨网 TURN 与 App 实测结果。

## H3 部署记录

部署和验证完成后，在 H3 工单评论中记录以下四项。访问密钥、TURN 共享密钥和 DNS API 凭证保留在 EC2 本机。[DKS-157](https://linear.app/dksun/issue/DKS-157)

- 部署方式。记录仓库提交、`deploy/install.sh`、已启用的 `mac-desktop.service` 和 `mac-desktop-turn.service`，以及 Go 数据目录 `/var/lib/mac-desktop`。
- 端口。记录实际的 Go HTTPS、TURN 监听和 UDP 中继范围。默认是 `9443/TCP`、`3478/UDP+TCP`、`5349/TCP`、`61000–61099/UDP`。
- 续期方式。记录 lego 使用的 DNS-01 服务商、`mac-desktop-certificate.timer` 和证书发布位置 `/etc/mac-desktop/tls/current`。
- 日志位置。记录 systemd journal 中的 `mac-desktop.service`、`mac-desktop-turn.service` 和 `mac-desktop-certificate.service`。

## 回滚

升级前以 root 创建备份，归档中包含本机密钥。

```bash
sudo sh -c 'umask 077; tar -C / -czf /root/mac-desktop-before-upgrade.tar.gz \
  etc/mac-desktop usr/local/lib/mac-desktop etc/systemd/system/mac-desktop.service \
  etc/systemd/system/mac-desktop-turn.service \
  etc/systemd/system/mac-desktop-certificate.service \
  etc/systemd/system/mac-desktop-certificate.timer'
```

升级失败时先停定时器和正在执行的续期，再停两个服务。恢复备份后，重读单元并启动服务和定时器。

```bash
sudo systemctl stop mac-desktop-certificate.timer mac-desktop-certificate.service
sudo systemctl stop mac-desktop.service mac-desktop-turn.service
sudo tar -C / -xzf /root/mac-desktop-before-upgrade.tar.gz
sudo systemctl daemon-reload
sudo systemctl enable --now mac-desktop.service mac-desktop-turn.service mac-desktop-certificate.timer
```

首次部署的回滚是在同一顺序下停掉服务，再用 `sudo systemctl disable mac-desktop-certificate.timer mac-desktop.service mac-desktop-turn.service` 移除开机自启。可保留本机文件供重试。以上命令只操作 Mac Desktop 单元和文件，xray 与 OpenVPN 继续运行，原防火墙规则照常生效。

## 为主机和控制端配置内置入口

管理台和 TURN 验证通过后，在 `macOS/RemoteDesktop.xcodeproj/project.pbxproj` 的项目级 `Release` 配置中，将 `BUILT_IN_SERVER_ADDRESS` 设为 `https://gamehub.systems:9443`。如果 H2 选用了其他 Go HTTPS 端口，这里同步更新。主机和控制端的 Release 构建共用这一个设置。Debug 沿用 `http://localhost:8080`。

以 Release 配置重建并安装两端，清除测试机已有的 `serverAddress` 开发覆盖及启动参数。分别在主机和控制端的设置中填写访问密钥，确认两个设备在管理台上线，再按 [DKS-158](https://linear.app/dksun/issue/DKS-158) 验证跨网会话。

## 仓库内验证

在开发机安装 [ShellCheck](https://github.com/koalaman/shellcheck/releases)。从仓库根目录运行 `scripts/verify.sh`。部署检查会运行 ShellCheck 和两个脚本的 dry-run，预览仅输出操作，无需 root、systemd 或 DNS 凭证。
