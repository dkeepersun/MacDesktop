# 首尔 EC2 部署 Go 服务和 coturn

## 前提

- H1 确认 Route 53 的 `dkeepersun.com` 公有托管区中，`desktop.dkeepersun.com` 的 A 记录已公开解析到 EC2 公网 IPv4 `15.165.83.13`。[H1（DKS-153）](https://linear.app/dksun/issue/DKS-153)
- [H2（DKS-154）](https://linear.app/dksun/issue/DKS-154) 确认 Amazon Linux 2023 实例、公网 IP、实例私网 IPv4 和下表的安全组放行。若机器还有防火墙规则，由 H2 确认同一组端口的可达性。

| 入站端口 | 用途 |
| --- | --- |
| 9443/TCP | Go 服务的管理台和 WSS 信令 |
| 3478/UDP、3478/TCP | STUN 与 TURN |
| 5349/TCP | TURN over TLS |
| 61000–61099/UDP | coturn 按需分配的中继端口 |

`9443` 避开 xray 的 `443/TCP` 和 `8443/TCP`。OpenVPN 继续使用 `1194/UDP`。`80/TCP` 未开放，`443/TCP` 已由 xray 使用，因此使用 DNS-01，通过 DNS TXT 记录验证域名。Go 服务的默认公开地址为 `https://desktop.dkeepersun.com:9443`。coturn 以 EC2 网卡私网 IPv4 绑定监听和中继地址，并将弹性公网 IPv4 通告给设备。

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

- `deploy.env` 使用无引号、无空格的 `KEY=value`。在私密终端分别运行两次 `openssl rand -hex 32`，把结果填入 `MAC_DESKTOP_ACCESS_KEY` 和 `TURN_SHARED_SECRET`。安装脚本用同一个 TURN 密钥生成 coturn 的 `static-auth-secret`。示例已填好 `TURN_REALM`、`TURN_URLS` 和 `TURN_PUBLIC_IP`。脚本从 `ip -4 route get 15.165.83.13` 的 `src` 字段读取 EC2 网卡私网 IPv4，并生成 `external-ip=15.165.83.13/<私网 IPv4>`。旧配置若包含 `TURN_PRIVATE_IP`，可以删掉该行，或确保它与探测结果一致。保留示例中的证书路径。若 H2 选用了其他 Go HTTPS 端口，同步修改 `MAC_DESKTOP_PORT`、安全组和下文的访问地址。
- `acme.env` 使用 systemd `EnvironmentFile` 语法。按下节配置 Route 53 凭证，再执行安装。

### Route 53 DNS-01

首选为 EC2 配置 IAM 实例角色，让 lego 通过 AWS SDK 的默认凭证链获取短期凭证。将下面的策略加到实例角色，其中 `HOSTED_ZONE_ID` 替换成 `dkeepersun.com` 公有托管区的实际 ID。修改权限限于 `_acme-challenge.desktop.dkeepersun.com` 的 TXT 记录。若已有实例角色，保留该角色的既有权限。[lego Route 53 配置](https://go-acme.github.io/lego/dns/route53/) · [Route 53 记录权限](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/resource-record-sets-permissions.html)

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "route53:ChangeResourceRecordSets",
      "Resource": "arn:aws:route53:::hostedzone/HOSTED_ZONE_ID",
      "Condition": {
        "ForAllValues:StringEquals": {
          "route53:ChangeResourceRecordSetsNormalizedRecordNames": "_acme-challenge.desktop.dkeepersun.com",
          "route53:ChangeResourceRecordSetsRecordTypes": "TXT"
        }
      }
    },
    {
      "Effect": "Allow",
      "Action": "route53:ListResourceRecordSets",
      "Resource": "arn:aws:route53:::hostedzone/HOSTED_ZONE_ID"
    },
    {
      "Effect": "Allow",
      "Action": "route53:GetChange",
      "Resource": "arn:aws:route53:::change/*"
    },
    {
      "Effect": "Allow",
      "Action": "route53:ListHostedZonesByName",
      "Resource": "*"
    }
  ]
}
```

在 EC2 的 `/etc/mac-desktop/acme.env` 中填入实际邮箱和托管区 ID。签发单元用 `--domains ${TURN_REALM}` 请求 `desktop.dkeepersun.com` 的证书。

```dotenv
ACME_EMAIL=owner@example.invalid
ACME_DNS_PROVIDER=route53
AWS_REGION=ap-northeast-2
AWS_HOSTED_ZONE_ID=HOSTED_ZONE_ID
```

如果无法使用实例角色，可用附有同一策略的 IAM 用户密钥。只在 EC2 的 `acme.env` 中追加 `AWS_ACCESS_KEY_ID` 和 `AWS_SECRET_ACCESS_KEY` 实际值。

### 其他 DNS 服务商

若 DNS 切换到其他服务商，按对应的 lego 文档更换服务商代号及凭证变量。以 Cloudflare 为例，在本机 `acme.env` 中使用以下内容，令牌仅授权相应域名区域的 Zone Read 和 DNS Edit，A 记录设为「仅 DNS」。[lego DNS 提供商](https://go-acme.github.io/lego/dns/)

```dotenv
ACME_EMAIL=owner@example.invalid
ACME_DNS_PROVIDER=cloudflare
CLOUDFLARE_DNS_API_TOKEN=<在EC2本机填入实际token>
```

密钥、DNS 凭证、ACME 账户与证书私钥保存在 EC2 的本机配置和状态目录里。配置文件归 root 所有，权限为 `0600`。coturn 的渲染配置仅 root 与 coturn 服务账号可读，两个服务账号通过 `mac-desktop-tls` 组读取发布后的证书和私钥。

### 执行安装

在仓库根目录先查看 dry-run，然后执行安装。

```bash
bash deploy/install.sh --dry-run
sudo bash deploy/install.sh \
  .cache/deploy/mac-desktop \
  .cache/deploy/coturn-4.19.2/bin/turnserver \
  .cache/deploy/lego \
  /etc/mac-desktop/deploy.env
```

安装脚本先检查端口。若发现其他进程占用，脚本报告端口、协议及 `ss` 的进程信息并退出。重复运行允许 Mac Desktop 当前服务占用自己的端口。Go 服务和本部署的 coturn 会重启，现有会话会断开。脚本分别等待最多 30 秒，确认 Go 服务在回环地址返回 HTTPS 响应，且 coturn 已监听 3478/TCP 和 3478/UDP，并在私网 IPv4 的 5349/TCP 上完成可信的 TLS 握手，然后设置开机自启。超时会打印对应服务的状态和近期日志。重启后在线设备会重新登记。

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
domain=desktop.dkeepersun.com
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

准备一台受控的外网测试机，安装包含 `turnutils_peer` 和 `turnutils_uclient` 的 coturn 工具包。在 Amazon Linux 2023 上也可按前面的构建步骤生成这两个工具。运行 `turnutils_peer -L 0.0.0.0 -p 3480`，确认测试机的公网 IPv4 可接收来自 EC2 的 UDP 3480。用该 IPv4 作为 `peer_ip`，从同一台测试机另开终端运行以下命令，验证实际的公网中继端口。

```bash
domain=desktop.dkeepersun.com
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
turnutils_uclient -y -n 10 -p 3478 -u "$turn_user" -w "$turn_password" "$domain"
unset turn_user turn_password
openssl s_client -brief -verify_return_error -verify_hostname "$domain" \
  -connect "$domain:5349" -servername "$domain" </dev/null
```

前三个 TURN 命令用外网 echo peer 覆盖 UDP、TCP 和 TLS。第四条用 `-y` 让两个客户端通过同一个 coturn 的中继地址互发。各命令应分配中继地址且发送、接收包数相同。TLS 检查应验证域名和证书链成功。测试结束后停止 `turnutils_peer`。

H4 验收时，在主机和控制端的临时测试构建中，将 `macOS/RemoteDesktopKit/Sources/RemoteCore/WebRTCSession.swift` 的 `RTCConfiguration.iceTransportPolicy` 设为 `.relay`。让两台设备分别在不同网络连接同一个 coturn，确认会话显示「中继」且画面和键鼠可用。测试结束后恢复默认策略。[DKS-158](https://linear.app/dksun/issue/DKS-158)

定时器每天首尔时间 03:00 后随机延迟最多一小时运行。关机错过的任务在下次开机后补跑。lego 首签或续期成功后，钩子验证证书链、域名和密钥，成对切换 `/etc/mac-desktop/tls/current`。签发或证书校验失败时继续使用先前发布的证书。Go 服务在新握手时热加载，已有 WSS 连接继续运行。钩子通过 `127.0.0.1:5349` 的新 TLS 握手比较 coturn 提供的证书与发布文件的 SHA-256 指纹。指纹不符或握手失败时，钩子重启 coturn 后复查。coturn 重启会断开当时的中继会话。若复查仍失败，日志会记录错误，定时器下次运行时继续核对。

```bash
sudo systemctl start mac-desktop-certificate.service
sudo journalctl -u mac-desktop-certificate.service -n 40 --no-pager
sudo openssl x509 -in /etc/mac-desktop/tls/current/fullchain.pem -noout -serial -dates
```

命令会检查续期是否到期。验证实际续期时，保持一条经 TURN 中继的会话，并记录 Go 服务的 `MainPID`。续期后确认 Go 服务 PID 保持一致，若 coturn 重启则验证中继会话能重新建立。使用 `openssl s_client -connect "$domain:5349" -servername "$domain" </dev/null | openssl x509 -noout -serial` 查看 coturn 对新握手返回的证书序列号，再用端口 `9443` 验证 Go 服务。两者应与发布文件里的序列号一致。H3 记录部署和管理台结果，H4 记录跨网 TURN 与 App 实测结果。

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

在 `macOS/RemoteDesktop.xcodeproj/project.pbxproj` 的项目级 `Release` 配置中，`BUILT_IN_SERVER_ADDRESS` 已设为 `https://desktop.dkeepersun.com:9443`。如果 H2 选用了其他 Go HTTPS 端口，在这里同步更新。主机和控制端的 Release 构建共用这一个设置。Debug 沿用 `http://localhost:8080`。

以 Release 配置重建并安装两端，清除测试机已有的 `serverAddress` 开发覆盖及启动参数。分别在主机和控制端的设置中填写访问密钥，确认两个设备在管理台上线，再按 [DKS-158](https://linear.app/dksun/issue/DKS-158) 验证跨网会话。

## 仓库内验证

在开发机安装 ShellCheck。从仓库根目录运行 `scripts/verify.sh`。部署检查会运行 ShellCheck、两个脚本的 dry-run 和部署入口回归。回归在临时目录模拟 Linux 服务和网络命令。检查无需 root、systemd 或 DNS 凭证。[ShellCheck](https://github.com/koalaman/shellcheck/releases)
