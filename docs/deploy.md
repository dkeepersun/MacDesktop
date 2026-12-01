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

SSH 的 `22/TCP` 对公网开放。建议关闭 SSH 密码登录，只允许密钥登录。如果 root 密码已泄露，立即更换。SSH 设置由 dk 管理。

部署命令在 Mac 上的仓库根目录执行，部署的是当前检出的版本。Mac 需要 Go（版本见 `server/go.mod`）和能登录 EC2 的 SSH 密钥。EC2 需要能访问 GitHub 和 Amazon Linux 的软件源，用于下载 lego、coturn 源码和编译依赖。

## 一条命令部署和升级

在 Mac 上的仓库根目录执行下面这条命令。首次部署和以后每次升级都用它。

```bash
scripts/deploy-ec2.sh ec2-user@desktop.dkeepersun.com
```

脚本依次完成以下几步，SSH 使用本机的配置和密钥：

1. `scripts/build-deploy-bundle.sh` 用当前检出构建部署包 `.cache/deploy/MacDesktop-Server-<版本>-linux-amd64.tar.gz`，旁边生成同名 `.sha256`。它就是发布目录里的 linux-amd64 服务端包（见 [release.md](release.md) 的「Go 服务安装包」），只是构建号换成当前的 Git 提交：包里有 `linux/amd64` 的 Go 服务 `bin/mac-desktop-server`（t3.medium 是 `x86_64`）、`deploy/` 下的安装和卸载脚本、systemd 单元、`README.md`，以及记录「<版本> (<Git 提交>)」的 `VERSION`。`<版本>` 取自 Xcode 工程的 `MARKETING_VERSION`。
2. 用 `scp` 把部署包和 `.sha256` 复制到 EC2，先核对校验和，再解压到 `~/mac-desktop-bundle`，替换上一次的部署包。早先手动部署用的 `~/mac-desktop-deploy` 等目录不会被动到。
3. 在 EC2 上执行 `sudo bash mac-desktop-bundle/MacDesktop-Server-<版本>-linux-amd64/install.sh`。

要部署一个已经发布的版本，而不是当前检出，把发布目录里的包交给 `--bundle`。校验和从同目录的 `SHA256SUMS` 里取：

```bash
scripts/deploy-ec2.sh --bundle dist/releases/<版本>/MacDesktop-Server-<版本>-linux-amd64.tar.gz ec2-user@desktop.dkeepersun.com
```

`--bundle` 只接受 `MacDesktop-Server-<版本>-linux-amd64.tar.gz`。以前的 `mac-desktop-deploy-*.tar.gz` 不再生成，也不再接受。

### 首次运行：生成配置，填写 DNS-01 设置

`/etc/mac-desktop/deploy.env` 不存在时，安装脚本按 `deploy/env.example` 生成它，并用 `openssl rand -hex 32` 生成 `TURN_SHARED_SECRET`。示例里已经填好 `TURN_REALM`、`TURN_URLS` 和 `TURN_PUBLIC_IP`。`acme.env` 不存在时，脚本生成一份带空白项的模板。两个文件都归 root 所有，权限为 `0600`。已有的文件一律不改。

只要 `acme.env` 里还有空白项，脚本就列出这些项，提示「fill in … then run the same command again」，然后停止，不改动系统里的其他东西。登录 EC2 填写：

```bash
sudoedit /etc/mac-desktop/acme.env
```

按下面「Route 53 DNS-01」一节填写 `ACME_EMAIL` 和 `AWS_HOSTED_ZONE_ID`。同时确认 `deploy.env` 里的域名和公网 IPv4 与 EC2 一致（`sudoedit /etc/mac-desktop/deploy.env`）。改用其他 Go HTTPS 端口时，同步修改 `MAC_DESKTOP_PORT`、安全组和下文的访问地址。然后在 Mac 上再执行一次同一条命令。

`deploy.env` 使用无引号、无空格的 `KEY=value`。脚本从 `ip -4 route get <TURN_PUBLIC_IP>` 的 `src` 字段读取 EC2 网卡私网 IPv4，并生成 `external-ip=<公网 IPv4>/<私网 IPv4>`。旧配置若包含 `TURN_PRIVATE_IP`，可以删掉该行，或确保它与探测结果一致。保留示例中的证书路径。`acme.env` 使用 systemd `EnvironmentFile` 语法。

**部署后立即登录管理台修改 admin 的密码**：用户名 `admin`，初始密码 `123qwe`（ADR 0005）。改密码之前，任何知道初始密码的人都能登录管理台。

主机和控制端用管理员在管理台开通的账号登录，不再需要访问密钥（DKS-266）。DKS-266 之前生成的 `deploy.env` 里还有 `MAC_DESKTOP_ACCESS_KEY` 这一行：升级时安装脚本打印 `ignoring MAC_DESKTOP_ACCESS_KEY` 并跳过它，不写进 `server.env`，升级照常进行。可以用 `sudoedit /etc/mac-desktop/deploy.env` 删掉这一行。

### 删除访问密钥（DKS-266）的升级顺序

这一步之后 Go 服务只接受设备凭证登记，**不能再回到访问密钥**：

1. 在管理台给每个使用者建好账号，让每台主机和控制端都用账号登录一次，确认它们在管理台出现在所属账号下面，而不是「未关联账号」下面。
2. 再部署 Go 服务。部署之后，没登录的设备（包括只认识访问密钥的旧 App）登记时被以 `4006` 关闭，关闭原因是「需要登录账号：请升级到最新版本并登录」。旧 App 显示「请升级到最新版本」并停止重连；DKS-257 之前的 App 原样显示这句话。
3. 最后发布新版 App。新版没有访问密钥的设置，启动时删除钥匙串里旧的访问密钥；没登录时直接打开登录。

回滚 Go 服务（见「回滚」）能让旧版 Go 服务再接受访问密钥，但新版 App 已经没有访问密钥，只能用设备凭证登记。

### coturn 和 lego

第一次完整安装时，脚本（`deploy/fetch-dependencies.sh`）按 `uname -m` 下载对应架构（`x86_64` 或 `aarch64`）的 [lego v5.7.0](https://github.com/go-acme/lego/releases/tag/v5.7.0) 官方发行包和 coturn 4.19.2 的源码，先核对 SHA-256（两个架构各有固定的 lego 校验和，来源见 DKS-507），再用 `dnf` 安装编译依赖并构建 `turnserver`，需要几分钟。校验不通过时脚本停止，不安装这个依赖，也不改动 Mac Desktop 的服务和文件。结果缓存在 `/var/cache/mac-desktop`，以后升级直接复用。编译依赖是系统级的软件包，在下面的备份之前安装，回滚不会卸载它们。coturn 编译时须找到 `libsystemd`，以便通知 systemd 服务已就绪。lego 支持 Cloudflare 和 Route 53 等多家 DNS 服务商，用同一条 `run` 命令完成首签和续期，这里使用其默认的完整证书链，定时任务交由 systemd。

### 从早先的手动部署升级

按旧版文档用四参数 `install.sh` 部署过的 EC2，直接执行上面的一条命令即可升级：已有的 `deploy.env` 和 `acme.env` 原样保留，`acme.env` 里不能有空白项；第一次升级时 coturn 会按固定版本重新编译一次到 `/var/cache/mac-desktop`；升级前照常备份。原来的部署工作目录（例如 `/root/mac-desktop-deploy`）不再使用，确认升级成功后可以自行删除。

### 最低协议版本：让过时的 App 提示升级

Go 服务用两个可选变量拒绝过时的 App 登记（DKS-257，规则见 [ARCHITECTURE.md](ARCHITECTURE.md) 的「信令协议版本」）：

| 变量 | 默认 | 含义 |
| --- | --- | --- |
| `MAC_DESKTOP_MIN_PROTOCOL_VERSION` | `0` | Go 服务接受的最低信令协议版本。`0` 接受所有 App，包括不带协议版本的旧 App。 |
| `MAC_DESKTOP_MIN_APP_VERSION` | 无 | 第一个支持该协议的 App 版本，例如 `0.2`。最低协议版本大于 `0` 时必填，用于提示「请升级到 0.2 或更高版本」。 |

设置方法：登录 EC2，执行 `sudoedit /etc/mac-desktop/deploy.env`，加上两行，然后在 Mac 上再执行一次部署命令：

```dotenv
MAC_DESKTOP_MIN_PROTOCOL_VERSION=1
MAC_DESKTOP_MIN_APP_VERSION=0.2
```

```bash
scripts/deploy-ec2.sh ec2-user@desktop.dkeepersun.com
```

安装脚本把两个值写进 `/etc/mac-desktop/server.env`，然后重启 Go 服务。脚本按 Go 服务启动时的规则检查取值：最低协议版本是非负整数（脚本另限最多 9 位）；最低协议版本大于 `0` 时必须设置 App 版本，它以数字开头，只含数字、字母、`.`、`+`、`-`，最多 32 个字符。最低协议版本为 `0` 时，和 Go 服务一样不检查 App 版本。只要有一项不符，脚本就报出变量名和原因并退出。这时还没有备份、没有改文件、也没有重启服务，正在运行的 Go 服务不受影响。

升级时，`deploy.env` 里没写的值沿用 `server.env` 里原来的值，包括以前直接手改 `server.env` 设置的值，脚本会打印「keeping … from /etc/mac-desktop/server.env」。`deploy.env` 里写了的值以它为准。只有一个例外：`deploy.env` 写了最低协议版本，就不再沿用原来的 App 版本，免得新的协议版本配上旧协议的 App 版本、提示升级到错误的版本，所以调高协议版本时要两行一起写。只改提示里的 App 版本时，只写 `MAC_DESKTOP_MIN_APP_VERSION` 一行即可。要撤销限制，在 `deploy.env` 里写 `MAC_DESKTOP_MIN_PROTOCOL_VERSION=0`，再部署一次；只删掉这一行不会撤销。

确认当前生效的值：

```bash
sudo grep '^MAC_DESKTOP_MIN_' /etc/mac-desktop/server.env
sudo journalctl -u mac-desktop.service -n 20 --no-pager
```

#### 发布顺序：先升级 Go 服务，再发新 App，最后才调高最低版本

1. **先升级 Go 服务。** 新 App 可能会发送旧 Go 服务不认识的断开原因，旧 Go 服务会以 1008 关闭它的连接，App 反复重连，而且没有提示。所以先用上面的命令把 Go 服务升级到支持新 App 的版本。这一步保持 `MAC_DESKTOP_MIN_PROTOCOL_VERSION=0`。
2. **再发新 App。** 把新的主机和控制端装到所有 Mac 上。旧 App 在这段时间照常可用。
3. **最后才调高最低版本。** 只有当新 App 依赖 Go 服务的新行为、旧 App 已无法正常工作时才调高（协议版本什么时候加一，见 ARCHITECTURE.md）。确认所有主机和控制端都已升级，或者有意让剩下的旧 App 停用时，再按上面的方法设置。调高后，旧 App 登记时被 `4006` 拒绝：DKS-257 及以后的 App 显示「请升级到 0.2 或更高版本」，不再自动重连；更早的 App 会显示同样的文字，但仍会反复重连。

调高之后发现还有设备没升级，在 `deploy.env` 里改回 `0` 再部署一次。之后控制端要重启 App 才会重新连接，主机可以在菜单里手动重试。

### 不经 Mac 脚本的安装

也可以手动完成同样的步骤：在 Mac 上执行 `scripts/build-deploy-bundle.sh`（或者用发布目录里的 linux-amd64 包），把部署包复制到 EC2，然后在 EC2 上执行：

```bash
mkdir mac-desktop-bundle
tar -xzf MacDesktop-Server-<版本>-linux-amd64.tar.gz -C mac-desktop-bundle
sudo bash mac-desktop-bundle/MacDesktop-Server-<版本>-linux-amd64/install.sh
```

arm64 的 Linux 机器（例如 Graviton）用 `MacDesktop-Server-<版本>-linux-arm64.tar.gz`，步骤相同。arm64 上的 coturn 编译还没在真机上验证过。

需要自己指定二进制和环境文件时，仍可使用 `sudo bash deploy/install.sh GO_BINARY TURN_BINARY LEGO_BINARY ENV_FILE`。这种用法不生成配置，也不下载依赖，`/etc/mac-desktop` 和 `acme.env` 须事先准备好。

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

### 安装过程

先查看安装脚本会做什么：

```bash
bash deploy/install.sh --dry-run
```

安装脚本先检查端口。若发现其他进程占用，脚本报告端口、协议及 `ss` 的进程信息并退出，现有服务和文件保持原样，也不生成备份。重复运行允许 Mac Desktop 当前服务占用自己的端口。端口不会改到 xray 的 `443/TCP`、`8443/TCP` 和 OpenVPN 的 `1194/UDP`。

升级已有安装时，脚本在改动 Mac Desktop 的任何文件之前把当前安装备份到 `/var/backups/mac-desktop/mac-desktop-<UTC 时间>-<序号>.tar.gz`，只保留最近 5 份。备份失败时安装停止，不做任何改动。备份包含 `/etc/mac-desktop`（含本机密钥和证书）、`/usr/local/lib/mac-desktop` 的程序、Mac Desktop 的 systemd 单元，以及数据目录 `/var/lib/mac-desktop`（含事件日志 `events/`）和 ACME 状态目录 `/var/lib/mac-desktop-acme`。备份目录和文件只有 root 能读，其中也包含已经更换过的旧密钥。

安装中途失败后再次执行同一条命令，脚本不会再做备份，以免用半新半旧的状态挤掉上一份正常的备份。服务没能启动时，错误信息会给出回滚命令。安装在远端执行，SSH 断线会让它停在半途；遇到这种情况，重新执行同一条命令，或者回滚。

随后 Go 服务和本部署的 coturn 会重启，现有会话会断开。脚本分别等待最多 30 秒，确认 Go 服务在回环地址返回 HTTPS 响应，且 coturn 已监听 3478/TCP 和 3478/UDP，并在私网 IPv4 的 5349/TCP 上完成可信的 TLS 握手，然后设置开机自启。超时会打印对应服务的状态和近期日志。重启后在线设备会重新登记。

Go 服务将设备登记（以及以后的账号数据）保存到 `MAC_DESKTOP_DATA_DIR`，本部署使用 `/var/lib/mac-desktop`。升级不会改动这个目录。systemd 以 `0700` 权限创建目录，并以 `mac-desktop` 服务账号检查目录可写后启动服务。重启后，管理台仍列出已登记的设备，设备重连前显示为离线，活动会话列表为空。参见[设备登记备份和恢复](deploy-device-registry.md)。

管理台「事件」页的事件日志（DKS-513）也在这个目录里：`/var/lib/mac-desktop/events/`（`0700`），每天一个 `YYYY-MM-DD.jsonl`（`0600`，按 UTC 日期）。Go 服务只保留 30 个日期文件，即今天和之前 29 天的，更早的自动删除，不需要另配清理。记录里有账号邮箱、设备名和来源 IP 这些个人数据，没有密码、设备凭证、分享码、TURN 密钥、会话 ID 和登记密钥；登录失败时只有邮箱属于已有账号才记下，否则记「未知账号」。

事件日志的写盘量有上限（DKS-530），不会把和 `accounts.json`、`devices.json` 同一块的盘写满：每个日期文件最多 50 MB，达到后写一条「事件文件已满」，当天之后的事件只计数，在「事件」页显示没保存的条数。登录失败不用登录就能造成，每天最多只能占其中 20 MB（DKS-540），用完后只计数，剩下的空间留给登录成功、设备上下线、会话和 admin 的操作，所以匿名流量挤不掉当天的审计记录。不计入登录限速的失败（被限速、设备凭证失效、没有设备凭证等，谁都能反复触发）每个来源 IP 和原因每分钟只写第一条，下一分钟补一条带次数的记录；同一分钟里来源超过 4096 个时，多出来的合成一条「其他地址」。客户端填的设备名只留可打印字符，登录失败里最多 64 个字符。磁盘写满或目录不可写时，Go 服务只在日志里记一条 `event log: …`，信令和管理台照常工作，只是这段时间的事件没有保存。

`events/` 跟着数据目录走：升级前的备份、`--rollback` 和卸载保留的规则都和 `devices.json`、`accounts.json` 一样（见上面「安装过程」里的备份和下面的「回滚」）。**备份里的事件文件不受 30 天保留期限制**：最近 5 份升级备份和 `pre-rollback.tar.gz` 里，可能还有早于 30 天的邮箱和 IP，要按个人数据的保留要求处理这些备份（不再需要时从 `/var/backups/mac-desktop` 删掉）。回滚把旧的日期文件放回 `events/` 后，Go 服务启动时会把超出 30 天的那些删掉。

### 管理台的中继流量（DKS-514）

管理台「当前会话」和「最近会话」里有「中继流量」一列，总览里有「本月中继流量」和流量最大的前 5 台设备。这些数都来自 coturn 自己统计的字节数。coturn 4.19.2 有几种方式能拿到这个数，只有 usage 日志行不需要新增依赖，所以用它；Prometheus 和 redis 统计都要额外编译库。调研结论见 [DKS-514](https://linear.app/dksun/issue/DKS-514)。

**流量从哪里来**

- `turnserver.conf` 打开了 `verbose`（普通级别），同时用 `log-file`、`simple-log` 和 `no-stdout-log` 把 coturn 的日志只写进 `/var/log/mac-desktop-turn/turn.log`，不再进 journal。
- 每个中继分配每累计 4096 个包，以及关闭时，coturn 各写一行 `usage:` 和一行 `peer usage:`，记的是距上一行的收发字节增量。`usage:` 是 TURN 客户端和 coturn 之间的流量，`peer usage:` 是中继端口和对端之间的流量。Go 服务每 10 秒从上次读到的位置接着读。
- **只认通过认证的会话**：coturn 在校验凭证之前就记下了请求里的用户名，没通过认证的会话关闭时照样写 usage 行。所以只有满足下面两个条件的 usage 行才算到设备上：
  - 同一个 coturn 会话号之前出现过 `incoming packet ALLOCATE processed, success`；
  - 那一行的用户名和这一行相同。

  其余的 usage 行都算进「未归属」。Go 服务把通过认证的会话号记在 `relay-traffic.json` 里，最多记 4096 个，满了先挤掉最早过期的。coturn 的会话号每次重启都从头按顺序编，可以预测，所以会话号只在确定还是同一个会话时才留着（DKS-583）：
  - 会话结束（`closed (2nd stage)`）时去掉；
  - 每次轮询都去掉凭证过期超过 1 小时的；
  - coturn 重启（`Coturn Version`）时全部清空；
  - 有内容没读到时也全部清空，因为没读到的部分里可能就有 `Coturn Version`：`turn.log` 换了文件（inode 变了）、被别人清空（比如下面的定时器），或者有内容被跳过（`skippedBytes` 增加，包括清空时 coturn 正好写了半行）。这时还在进行的中继会话，之后的流量算进「未归属」。比如 Go 服务停了一分钟以上、定时器清空过 `turn.log`，Go 起来后，之前开始的中继会话就都算「未归属」。
  - 「被别人清空」只能在文件比上次读到的位置短时发现。如果清空之后、Go 下次读之前，coturn 又写回了更多内容，Go 会从中间接着读，发现不了；这时只靠上面按凭证过期时间的清理兜底。
- **归到设备和会话**：用 TURN 用户名「过期时间:installationID」找到设备，过期时间减 12 小时就是会话的开始时间，再按这个时间找到会话，允许 30 秒误差。所以 Go 服务重启后 App 自动恢复的会话也能对上。
  - 对不上会话的流量，只算到设备上。
  - 不是已登记设备的流量，算进「未归属」。
  - 会话结束后，coturn 在中继分配关闭时写的最后一行仍然算进这次会话，最晚大约 10 分钟。
- **显示的是收加发**：每个会话的数是 coturn 收到和发出的字节之和，可以直接和 EC2 网卡的「进 + 出」比较。AWS 只对出站计费；中继收到多少就转发多少，所以出站大约是这个数的一半。

**误差**

- 数的是 TURN 报文本身的字节，不算 IP/UDP 头（每个包 28 字节）。约 1200 字节的视频包，比网卡统计**少 2–3%**；走 TCP/TLS 时少得更多。
- 会话进行中，显示的数最多落后 4096 个包（约 5 MB）。
- coturn 被强行杀掉或崩溃时，每个中继分配最后不到 4096 个包的那一段会丢。
- 两端都经同一台 coturn 中继（relay-relay）时，两个中继端口之间那一段走本机回环，不经过网卡：
  - 控制端上报的路径是 relay/relay 时，`peer usage` 不计入；
  - 控制端没上报路径时会计入，这种会话最多**多算一倍**。
- 清空 `turn.log` 时，会丢掉一部分没读的内容，丢的部分计入 `relay-traffic.json` 的 `skippedBytes`，统计因此偏少：
  - 有人刷请求、日志写得比 Go 读得快（见下面的「磁盘上限」）时，没读的部分都会丢；
  - 读完到清空之间 coturn 写的内容，Go 会先读掉，最多读 1 MB，多出来的会丢；
  - 读和清空之间只有几微秒，这期间写进来的一行也会丢。
- Go 服务没运行时，下面的定时器每分钟清空一次 `turn.log`，这段时间的流量不计入。

**按 UTC 划分**

「当天」「本月」都按 UTC 算，和 AWS 账单一致。

- 每天的合计按设备写成 `/var/lib/mac-desktop/events/relay-traffic-YYYY-MM-DD.json`（`0600`），由事件日志连同它自己的日期文件一起清理，保留 30 天。
- 本月合计存在 `/var/lib/mac-desktop/relay-traffic.json`（`0600`），和 coturn 日志读到的位置、通过认证的会话号一起保存，所以 Go 服务重启后不会重复计数。这个文件只保留当月和最近 30 天的每日合计。
- 这些文件里只有设备的角色、installationID、名称、字节数和 coturn 的会话号，没有 TURN 凭证，也没有 IP 地址。

**`turn.log` 里有什么、留多久**

- coturn 用 `verbose` 级别记录每个请求，包括没通过认证的请求。每行带有客户端的 `IP:端口`（例如 `closed … remote 203.0.113.7:5555`），还有 TURN 用户名，也就是过期时间和 installationID。
- 这些都是个人数据，所以 Go 服务把文件读到末尾后，遇到下面任一情况就清空它：
  - UTC 日期变了（首次运行时也算）；
  - 文件超过 4 MB。
- 所以文件里的内容通常不超过一天。
- 回滚到 DKS-514 之前的版本时，`install.sh --rollback` 会删掉 `turn.log`、tmpfiles 规则和下面的定时器（先 `systemctl disable`，不留悬空的 `timers.target.wants` 链接）；那个版本的 coturn 只写 journal。
- 卸载会删掉整个 `/var/log/mac-desktop-turn`。

**磁盘上限**

`verbose` 下，没通过认证的请求也会各记一行。为了防止有人刷请求把盘写满，有三道限制：

- **Go 服务读的时候**：
  - 日志文件属于 `mac-desktop-turn` 组，权限 `0660`。Go 服务加入这个组（`SupplementaryGroups=`），并且只对这个目录有写权限（`ReadWritePaths=`）。`simple-log` 保证 coturn 总是以追加方式打开这个文件，所以文件被清空后，coturn 从头接着写。
  - 每次最多读 8 MB。
  - 文件超过 64 MB，或者没读的部分超过 32 MB 时，不管读到哪里、文件是否还在变，都直接清空。这时日志里会记一条 `relay traffic: skipped …`。
- **不依赖 Go 服务**：`mac-desktop-turn-log.timer` 每分钟以 `mac-desktop-turn` 身份运行一次 `/usr/local/lib/mac-desktop/trim-turn-log`：
  - Go 服务（`mac-desktop.service`）没在运行时，清空 `turn.log`，因为没人读它。是否在运行看 `systemctl is-active` 的退出码：0 是在运行，3 是没在运行（包括 failed 和等待重启的 activating）；
  - 文件超过 128 MB 时，也清空；
  - `systemctl` 判断失败时（退出码是 1 等 0 和 3 以外的值，比如沙盒里连不上 D-Bus），Go 服务可能正在运行、正在读，所以不清空，只按 128 MB 的上限清，并在 `journalctl -u mac-desktop-turn-log.service` 里记一行 `trim-turn-log: systemctl is-active mac-desktop.service failed …`（DKS-583）。

  所以 Go 服务停着、或者卡住时，文件大约不会超过一分钟刷进来的量，加 128 MB。
- **tmpfiles**：7 天没有写入的文件，由 `/etc/tmpfiles.d/mac-desktop-turn.conf` 删除。

**出了问题**

- 读不到日志或存不了盘时，Go 服务在 journal 里记一条 `relay traffic: …`，信令和管理台照常工作。
- 存盘失败期间，Go 不会自己清空 coturn 的日志，存盘恢复后从原来的位置接着读。这期间文件的大小仍由上面的上限控制。
- coturn 自己的日志不再进 journal，排查 coturn 要看 `sudo tail -n 100 /var/log/mac-desktop-turn/turn.log`。里面最多是最近一天的内容。安装脚本等不到 coturn 就绪时，会把这个文件的最后 30 行打印出来。

**回滚**

- 回滚时，数据目录里的 `relay-traffic.json` 会恢复到备份时的状态。备份之后读过、已经清空的那部分流量不会重新计入，所以本月合计会少掉这段时间。
- 回滚到 DKS-514 之前的版本时，tmpfiles 规则、`mac-desktop-turn-log.timer` 和 `turn.log` 会一起删掉；定时器先 `systemctl disable` 再删单元文件。那个版本不会清理 `events/` 里的 `relay-traffic-*.json`，需要时可以手动删掉。

## 验证管理台、TURN 和续期

先在 EC2 查看服务和定时器。

```bash
systemctl status mac-desktop.service mac-desktop-turn.service --no-pager
systemctl list-timers mac-desktop-certificate.timer
sudo journalctl -u mac-desktop.service -u mac-desktop-turn.service \
  -u mac-desktop-certificate.service -n 80 --no-pager
# coturn 自己的日志只写在这里（DKS-514），最多保留最近一天：
sudo tail -n 80 /var/log/mac-desktop-turn/turn.log
```

从 EC2 以外的网络用浏览器打开 `https://desktop.dkeepersun.com:9443/`。管理台用**管理员**登录（DKS-487）：

- 登录表单填用户名 `admin`。第一次用初始密码 `123qwe` 登录后，管理台只显示「先修改 admin 的密码」，改完才能做别的。同一地址连续输错 5 次后要等 15 分钟。
- 登录后可以按账号查看设备、移除设备（立即断开），创建使用者（邮箱和初始密码）、重置使用者的密码、删除使用者（它的主机和控制端立即断开），以及修改 admin 的密码。浏览器会话 12 小时后过期。
- 使用者用管理员给的邮箱和密码在主机和控制端登录，App 里不能注册。

不登录时，下面的命令应返回 HTTP `200` 和只含登录表单的「管理台」页面，`/events` 应返回 `401`：

```bash
domain=desktop.dkeepersun.com
curl -fsS "https://$domain:9443/" | grep -E 'action="/admin/(login|setup)"'
curl -sS -o /dev/null -w '%{http_code}\n' "https://$domain:9443/events"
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

部署和验证完成后，在 H3 工单评论中记录以下四项。TURN 共享密钥和 DNS API 凭证保留在 EC2 本机。[DKS-157](https://linear.app/dksun/issue/DKS-157)

- 部署方式。记录仓库提交、`deploy/install.sh`、已启用的 `mac-desktop.service` 和 `mac-desktop-turn.service`，以及 Go 数据目录 `/var/lib/mac-desktop`。
- 端口。记录实际的 Go HTTPS、TURN 监听和 UDP 中继范围。默认是 `9443/TCP`、`3478/UDP+TCP`、`5349/TCP`、`61000–61099/UDP`。
- 续期方式。记录 lego 使用的 DNS-01 服务商、`mac-desktop-certificate.timer` 和证书发布位置 `/etc/mac-desktop/tls/current`。
- 日志位置。记录 systemd journal 中的 `mac-desktop.service`、`mac-desktop-turn.service` 和 `mac-desktop-certificate.service`，以及 coturn 的日志 `/var/log/mac-desktop-turn/turn.log`（coturn 只写这里，Go 服务读完后会清空，最多保留约一天，见「管理台的中继流量」）。

## 回滚

升级后出了问题，在 Mac 上执行：

```bash
scripts/deploy-ec2.sh --rollback ec2-user@desktop.dkeepersun.com
```

它在 EC2 上执行安装时留在程序目录里的 `sudo bash /usr/local/lib/mac-desktop/install.sh --rollback`，不依赖部署包。脚本先检查备份能否读取，读不了就什么都不改；然后把当前状态另存为 `/var/backups/mac-desktop/pre-rollback.tar.gz`，停掉证书定时器、正在执行的续期和两个服务，恢复最近一份备份，删掉备份之后续期产生、已不再使用的证书目录，重读单元，再启动服务和定时器，并确认两个服务在运行。要恢复更早的一份，在 EC2 上执行 `sudo ls /var/backups/mac-desktop` 选定文件，再执行 `sudo bash /usr/local/lib/mac-desktop/install.sh --rollback /var/backups/mac-desktop/<文件名>`。

回滚会把数据目录 `/var/lib/mac-desktop` 和 ACME 状态一起退回备份时的样子：备份之后新登记的设备和账号数据会被旧文件覆盖，之后新增的文件不会删除。事件日志也一样：备份时已有的日期文件退回备份时的内容（那一天备份之后的事件会丢掉），备份之后新建的日期文件保留，30 天后照常自动删除；DKS-513 之前的 Go 服务不读 `events/`，回滚到它时目录留着也不影响启动。需要找回被覆盖的数据时，从 `pre-rollback.tar.gz` 里取。回滚之后检查服务状态和日志（见上一节）。

**回滚到 DKS-487（admin 管理账号）之前的版本**：
- 新版 Go 服务第一次保存时，会把 `accounts.json` 改写成新格式：带 `admin`，去掉 `owner`。使用者在 App 里登录一次、管理员建使用者或改 admin 密码，都会触发保存。旧版遇到新格式会拒绝启动。
- 所以回滚一定要选**升级到 DKS-487 之前**的那份备份，不能只换回旧程序。之后创建的使用者和 admin 的改动会丢失。
- 回滚后如果再升级回新版，admin 会回到初始密码 `123qwe`，要立即重新登录修改。

### admin 被锁在外面

admin 忘了密码，或者被别人抢先改了密码时，在 EC2 上删掉 `accounts.json` 里的 `admin` 条目，admin 就回到初始密码 `123qwe`。使用者和设备凭证不受影响。

```bash
sudo systemctl stop mac-desktop.service
sudo cp -p /var/lib/mac-desktop/accounts.json /var/lib/mac-desktop/accounts.json.before-admin-reset
sudo python3 -c 'import json, sys; p = sys.argv[1]; d = json.load(open(p)); d.pop("admin", None); json.dump(d, open(p, "w"), indent=2)' /var/lib/mac-desktop/accounts.json
sudo systemctl start mac-desktop.service
```

然后立即打开管理台，用 `admin` / `123qwe` 登录并修改密码。Mac mini 上的 Go 服务也一样：先运行 `launchctl bootout gui/$(id -u)/com.dkeepersun.macdesktop.server` 停掉服务，再对 `~/Library/Application Support/mac-desktop-server/data/accounts.json` 做同样的修改，最后重新运行安装脚本。

首次部署没有备份可以恢复。要撤掉首次部署，用下面的卸载。

## 卸载

在 EC2 上解压出的部署包目录里执行：

```bash
sudo bash mac-desktop-bundle/MacDesktop-Server-<版本>-linux-amd64/uninstall.sh
```

它停掉并禁用证书定时器、正在执行的续期、Go 服务和 coturn，删掉 `/etc/systemd/system` 里的 Mac Desktop 单元和定时器、`/etc/tmpfiles.d/mac-desktop-turn.conf`、coturn 的日志目录 `/var/log/mac-desktop-turn`（里面有客户端地址）和程序目录 `/usr/local/lib/mac-desktop`。配置和密钥（`/etc/mac-desktop`，含证书）、数据目录 `/var/lib/mac-desktop`、ACME 状态、备份、依赖缓存和两个系统账号都保留，脚本会列出保留了哪些目录。之后再运行同一个包的 `install.sh` 就按保留的配置和数据重新装好。没有安装时，脚本提示「nothing to uninstall」，什么都不改。卸载只操作 Mac Desktop 的单元和文件，xray 与 OpenVPN 继续运行，原防火墙规则照常生效。

## 为主机和控制端配置内置入口

在 `macOS/RemoteDesktop.xcodeproj/project.pbxproj` 的项目级 `Release` 配置中，`BUILT_IN_SERVER_ADDRESS` 已设为 `https://desktop.dkeepersun.com:9443`。如果 H2 选用了其他 Go HTTPS 端口，在这里同步更新。主机和控制端的 Release 构建共用这一个设置。Debug 沿用 `http://localhost:8080`。

以 Release 配置重建并安装两端，清除测试机已有的 `serverAddress` 开发覆盖及启动参数。以 admin 登录管理台给使用者开通账号，在主机和控制端用这个账号登录，确认两个设备在管理台出现在这个账号下面并且在线，再按 [DKS-158](https://linear.app/dksun/issue/DKS-158) 验证跨网会话。

## 仓库内验证

在开发机安装 ShellCheck。从仓库根目录运行 `scripts/verify.sh`。部署检查会运行 ShellCheck、两个脚本的 dry-run 和部署入口回归。回归在临时目录模拟 Linux 服务和网络命令，覆盖首次运行生成配置、用部署包安装、最低协议版本的写入、沿用和校验、升级保留数据目录并生成备份、只保留最近 5 份备份、失败重试不覆盖备份、备份失败、回滚（含数据目录和证书软链接）、卸载保留配置和数据、coturn 的 usage 日志配置、tmpfiles 规则和日志上限定时器（安装、备份、回滚、卸载，以及 `trim-turn-log` 在 Go 服务停止和文件过大时清空日志、`systemctl` 判断失败时只按上限清空，回滚时先 disable 定时器，DKS-514、DKS-583）、按机器架构选 lego、依赖校验失败和端口冲突，并实际构建一次部署包，检查其中的文件清单、`VERSION` 和 Linux 程序；`deploy-ec2.sh` 用模拟的 `ssh`、`scp` 检查只接受 linux-amd64 服务端包、校验和可以取自发布目录的 `SHA256SUMS`。回归在 macOS 上运行，coturn 的实际下载和编译、GNU tar 的分支要在 EC2 上首次部署时验证。检查无需 root、systemd 或 DNS 凭证。[ShellCheck](https://github.com/koalaman/shellcheck/releases)
