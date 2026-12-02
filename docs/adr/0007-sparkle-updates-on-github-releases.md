# 主机和控制端用 Sparkle 2 自动更新，更新包放 GitHub Releases，先用 Apple Development 签名

**主机**和**控制端**都用 Sparkle 2 自己检查、下载和安装更新（DKS-501）。主机在没有**会话**、空闲 5 分钟后安装并自动重启；控制端在后台下载，退出时安装。发布脚本 `scripts/release.sh` 在打 DMG 和 .pkg 的同时，用 `ditto` 把两个 App 打成更新包 `MacDesktop-Host-<版本>-<构建号>.zip`、`MacDesktop-Controller-<版本>-<构建号>.zip`，用 Sparkle 的 `generate_appcast` 生成更新清单 `appcast-host.xml`、`appcast-controller.xml`，`--publish` 时一起传到公开仓库 `dkeepersun/MacDesktop` 的 GitHub Releases（DKS-502）。两个 App 的 `SUFeedURL` 指向最新 Release 里的 appcast（`…/releases/latest/download/appcast-host.xml`），appcast 里的下载地址指向它自己那个 Release 的资源（`…/releases/download/v<版本>-<构建号>/…zip`）。

签名先用现有的 Apple Development 证书，不等 Developer ID（dk 2026-11-30 决定，2026-12-02 裁定 DKS-502 不再等 DKS-523）。Sparkle 不看 Apple 的签名是哪一种，它认的是 EdDSA 签名：更新包和 appcast 都用同一把 EdDSA 私钥签名，App 里写着对应的公钥（`SUPublicEDKey`，来自 `macOS/Config/Updates.xcconfig`），并且要求 appcast 本身签名（`SURequireSignedFeed`）和解压前先验签名（`SUVerifyUpdateBeforeExtraction`）。

理由：现在每个版本都要有人把 DMG 拷到 Mac mini 和几台 MacBook 上手动覆盖，无人值守的主机尤其麻烦，主机和控制端版本不一致时新功能用不了。Sparkle 是 macOS 上不走 App Store 的事实标准；GitHub Releases 免费、仓库已经公开、`gh` 一条命令就能上传，不用另外维护下载服务器。

## Considered Options

- **等 Developer ID 再做**：付费开发者计划还没买，自动更新会被拖住。Apple Development 签名的 App 照样能被 Sparkle 更新，换签名身份只影响一次系统授权（见下文），dk 选择先做。
- **更新包放 EC2 上的 Go 服务旁边**：国内访问可能更快，但要自己维护 HTTPS 静态文件、容量和上传流程。先用 GitHub，下载问题严重时再另开单加镜像。
- **生成增量更新（delta）**：省流量，但两个 App 都不大，增量包还要保留旧版本的归档。`generate_appcast --maximum-deltas 0`，每次都下载完整的 zip。
- **appcast 保留历史版本**：Sparkle 只需要最新的一项，且每个 Release 有自己的 appcast，所以每份 appcast 只有本次发布这一项。
- **用 .pkg 作更新包**：`generate_appcast` 不支持 .pkg 更新，而且 .pkg 安装要管理员授权。更新用 zip，.pkg 只给首次安装。

## Consequences

- **在中国大陆下载可能慢或失败**：GitHub 的 Release 资源走 `objects.githubusercontent.com`，国内有时很慢甚至连不上。这只影响更新：Sparkle 下载失败时下次再试，已经装好的版本照常使用。问题严重时再加国内镜像或 EC2 备用地址（DKS-501 的 Out of Scope）。
- **私钥的保管**：EdDSA 私钥只放在发布用那台 Mac 的登录钥匙串里（Sparkle 的「Private key for signing Sparkle updates」），账户是本项目专属的 `com.dkeepersun.macdesktop`，不用 Sparkle 默认、所有 Sparkle 项目共用的 `ed25519`，三个 Sparkle 工具都带 `--account`。私钥由 dk 本人运行 `scripts/setup-update-signing.sh` 生成，agent 不代做，仓库和 CI 里都没有私钥。公钥提交在 `macOS/Config/Updates.xcconfig`。没有私钥时 `scripts/release.sh` 跳过 appcast 照常出 DMG；`--publish` 在构建之前就报错。`scripts/verify.sh --release-ci` 不读钥匙串，不需要私钥，也不需要 GitHub 登录。
- **私钥的备份**：私钥丢了，已经装好的 App 就再也认不出新版本的签名，只能让每台**设备**手动重装一次（最晚在换 Developer ID 那次）。所以生成后马上用 `scripts/setup-update-signing.sh --export <文件>`（即 `generate_keys -x`，在 `umask 077` 下写，文件从一开始就只有自己能读）离线备份，存进密码管理器或加密的 U 盘，再删掉导出的文件；换发布用的 Mac 时用 `--import <文件>`（即 `generate_keys -f`）恢复。私钥泄露时，拿到它的人可以给所有装好的 App 推送更新，所以导出的文件不能留在磁盘上、不能进仓库，也不能放在会被 iCloud 同步的桌面、文稿或 iCloud Drive 里。
- **换成 Developer ID 那一次要重新授权**：屏幕录制和辅助功能的授权跟着签名身份走。Sparkle 把签名身份变了的新版本照样装上，但第一次装上 Developer ID 签名的**主机**之后，Mac mini 上要有人重新授权一次屏幕录制和辅助功能，**控制端**也要重新授权辅助功能。之后的更新继续用同一个团队的 Developer ID 签名、Bundle ID 不变，授权会保留。换 Developer ID 的那个版本要在 Release 说明里写明这一步。
- **Sparkle 工具的版本**：发布脚本和设置脚本用的 `generate_keys`、`generate_appcast`、`sign_update` 来自 App 链接的同一个 Sparkle 发布包（当前 2.10.1，SwiftPM 下载的那个 zip），版本和 SHA-256 固定在 `scripts/sparkle_tools.py`，经 `scripts/cached_download.py` 缓存、重试和校验。升级 Sparkle 时两处一起改，`scripts/test_update_signing.py` 会检查两边一致。
- **appcast 发布前检查**：`generate_appcast` 在 App 的公钥和私钥不配对时不报错，只是悄悄不签更新包。`scripts/check_appcast.py` 检查版本（`sparkle:version` 是构建号，`sparkle:shortVersionString` 是版本）、下载地址、长度和两个签名，再用 `sign_update --verify` 验一遍，不通过就不发布。
- **Release 先建草稿**：`--publish` 先建草稿 Release 上传全部 12 个文件，全部传完再发布并设为 latest。上传中断时 App 看不到半个 Release。
