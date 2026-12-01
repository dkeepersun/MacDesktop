# MacDesktop Go 服务（Linux）

这个包里是 MacDesktop 的 Go 服务和 Linux 上的一键安装脚本。安装脚本用 systemd 运行 Go 服务和 coturn（TURN 中继），并用 lego 通过 DNS-01 自动签发和续期证书。脚本按 Amazon Linux 2023（`dnf`）编写，amd64 和 arm64 用同一套脚本。

```text
bin/mac-desktop-server   Go 服务（静态链接的 Linux 二进制）
install.sh               安装、升级（--rollback 回滚，--dry-run 只看步骤）
uninstall.sh             停止并移除服务，保留配置和数据
VERSION                  版本号和构建号
LICENSE
其余文件                 install.sh 用到的 systemd 单元、coturn 配置模板、证书钩子和依赖下载脚本
```

TURN 依赖会在安装时从源码编译：第一次安装时，`fetch-dependencies.sh` 下载 coturn 4.19.2 的源码，核对 SHA-256，用 `dnf` 装好编译依赖后编译 `turnserver`；同时按本机架构（`x86_64` 或 `aarch64`）下载 lego v5.7.0 的官方发行包并核对 SHA-256。校验不通过就停止，不装任何东西。结果缓存在 `/var/cache/mac-desktop`，以后升级直接复用。所以机器要能访问 GitHub 和系统的软件源。

## 直接运行

```bash
bin/mac-desktop-server --version
bin/mac-desktop-server --help
MAC_DESKTOP_DATA_DIR="$PWD/data" bin/mac-desktop-server -listen :8080
```

不设 `MAC_DESKTOP_DATA_DIR` 时，账号和设备只存在内存里，退出就没了。TLS 证书和 TURN 的设置见仓库里的 `docs/deploy.md`。

## 安装（开机自启）

```bash
sudo bash install.sh
```

- 第一次运行时生成 `/etc/mac-desktop/deploy.env`（含随机生成的 TURN 密钥）和 `/etc/mac-desktop/acme.env` 模板，然后停下。用 `sudoedit /etc/mac-desktop/acme.env` 填好 DNS-01 的设置，确认 `deploy.env` 里的域名和公网 IPv4，再运行一次同一条命令。
- 安装前检查端口冲突。启动后等待 Go 服务的 HTTPS 和 coturn 的 TURN、TURN over TLS 就绪，再设成开机自启。
- 装好后用浏览器打开 `https://<域名>:9443/`，用用户名 `admin`、初始密码 `123qwe` 登录管理台，**立即修改密码**。

先看安装脚本会做什么：`bash install.sh --dry-run`。

## 数据目录

| 路径 | 内容 |
| -- | -- |
| `/var/lib/mac-desktop` | Go 服务的数据：管理员、账号、设备凭证、设备登记、事件日志、中继流量合计 |
| `/etc/mac-desktop` | `deploy.env`、`acme.env`、生成的 `server.env` 和 coturn 配置、证书 |
| `/var/lib/mac-desktop-acme` | lego 的 ACME 账户和证书 |
| `/usr/local/lib/mac-desktop` | 程序：Go 服务、coturn、lego、证书钩子、`install.sh` 的副本 |
| `/var/backups/mac-desktop` | 升级前的备份，保留最近 5 份 |
| `/var/cache/mac-desktop` | 编译好的 coturn 和下载的 lego |
| `/var/log/mac-desktop-turn` | coturn 的日志 `turn.log`，含客户端地址；Go 服务读出中继流量后清空，最多保留约一天，卸载时删除 |

## 升级

解压新版的包，在新目录里再运行 `sudo bash install.sh`。升级前脚本先把当前安装（配置、程序、systemd 单元和数据目录）备份到 `/var/backups/mac-desktop`，备份失败就停止，不做任何改动。新版没起来时，错误信息会给出回滚命令。

## 回滚

```bash
sudo bash /usr/local/lib/mac-desktop/install.sh --rollback
```

恢复最近一份备份（数据目录也一起退回备份时的样子），当前状态另存为 `/var/backups/mac-desktop/pre-rollback.tar.gz`。要恢复更早的一份，在命令后面加上备份文件的路径。

## 卸载

```bash
sudo bash uninstall.sh
```

停掉并禁用 Go 服务、coturn 和证书定时器，删掉 systemd 单元和定时器、tmpfiles 规则、`/var/log/mac-desktop-turn` 和 `/usr/local/lib/mac-desktop`。配置、证书、数据、备份和系统账号都保留，以后再运行 `sudo bash install.sh` 会沿用它们。要彻底清除，确认不再需要后手动删除上表的目录。
