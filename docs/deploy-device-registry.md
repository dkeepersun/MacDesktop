# Go 服务设备登记的持久化与备份

EC2 的 `/etc/mac-desktop/server.env` 设置 `MAC_DESKTOP_DATA_DIR=/var/lib/mac-desktop`，与 `mac-desktop.service` 的 `StateDirectory=mac-desktop` 对应。将该目录放在重启后仍保留的磁盘上，由运行 Go 服务的 `mac-desktop` 用户独占读写。自行部署时先创建并授权目录。未设置 `MAC_DESKTOP_DATA_DIR` 时，本地开发沿用内存设备表。

同一目录里还有账号数据 `accounts.json`（管理员、账号和设备凭证，见 `docs/ARCHITECTURE.md`「账号接口」）和分享码 `share-codes.json`（DKS-488，只有摘要），备份和恢复时与 `devices.json` 一起处理。DKS-488 之前的 Go 服务不读 `share-codes.json`，回滚时它留在目录里也不影响启动。管理台的事件日志 `events/`（DKS-513，每天一个 JSONL 文件，自动只留 30 个日期文件）也在这个目录里；备份里的事件文件不受这个保留期限制，见 `docs/deploy.md`。`scripts/deploy-ec2.sh` 升级前的自动备份已经包含整个目录。

首次登记后，Go 服务在目录内创建权限为 `0600` 的 `devices.json`，以后以原子替换更新文件。文件保存设备名称、类型、安装 ID 和最后在线时间，用账号登录登记过的设备还记下所属账号（`accountId`，DKS-261）。DKS-261 之前的 Go 服务读不了带 `accountId` 的文件，会在启动时报错退出；`install.sh --rollback` 会把整个数据目录连同旧版程序一起恢复，不受影响。手动换回旧版程序时，要一并恢复升级前备份的 `devices.json`。最后在线时间在登记、服务观察到断开，以及收到 SIGTERM 或 SIGINT 正常停止时更新。正常停止会保存仍在线设备的停机时间，意外退出则保留最后一次成功保存的时间。DKS-266 之前用访问密钥登记的设备没有 `accountId`，它们不能再连接，管理台把它们列在「未关联账号」下，可以移除。在线连接与会话由运行中的服务管理。

重启后打开管理台，已登记的设备显示为离线，活动会话列表为空。设备重新连接后恢复在线。登记文件损坏或无法读取时，服务在启动日志中报告文件路径和原因并退出。通过 `journalctl -u mac-desktop.service` 查看错误。

重启时恢复完整的设备表。运行中发生设备断开时，服务最多保留最近的 64 台离线设备，淘汰结果一起保存。原先在线的设备按重启时刚断开处理。

## 备份

首次有设备登记后，即可从运行中的服务复制最近一次完整保存的快照。把备份存放在受限目录，并复制到独立磁盘或备份系统，避免与原盘一起丢失。

```sh
sudo install -d -m 0700 /var/backups/mac-desktop
sudo install -m 0600 /var/lib/mac-desktop/devices.json \
  "/var/backups/mac-desktop/devices-$(date -u +%Y%m%dT%H%M%SZ).json"
```

## 恢复

选定一份备份，替换示例中的源路径。先停止服务，保留一份现有文件供排查，再将备份写入同目录的临时文件并改名。文件必须是普通文件，且服务用户可读写。

```sh
sudo sh <<'SH'
set -eu
systemctl stop mac-desktop.service
install -d -m 0700 /var/backups/mac-desktop
if [ -f /var/lib/mac-desktop/devices.json ]; then
  install -m 0600 /var/lib/mac-desktop/devices.json \
    "/var/backups/mac-desktop/devices-before-restore-$(date -u +%Y%m%dT%H%M%SZ).json"
fi
install -o mac-desktop -g mac-desktop -m 0600 \
  /path/to/devices-backup.json /var/lib/mac-desktop/.devices-restore.json
mv -fT /var/lib/mac-desktop/.devices-restore.json /var/lib/mac-desktop/devices.json
systemctl start mac-desktop.service
SH
```

启动后在管理台确认恢复的设备已列出。恢复的登记采用备份时的名称和最后在线时间。
