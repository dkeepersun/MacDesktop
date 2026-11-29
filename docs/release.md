# 打包发布主机和控制端

在有 Go、Xcode 和项目 Apple Development 签名身份的 Mac 上，从仓库根目录运行发布脚本。

```bash
scripts/release.sh
```

脚本用现有 Release 配置构建和签名两个 App，并校验包含 WebRTC.framework 在内的完整签名。当前团队为 `Z55NXGS5PM`。发布时修改 Xcode 工程的 `MARKETING_VERSION`，两个 App 和 DMG 文件名共用该版本。一次发布共用 UTC 构建时间（`YYYYMMDDHHmm`）作为构建号。「关于 MacDesktop Host」在主机菜单栏面板里，「关于 MacDesktop Controller」在控制端的 App 菜单里。两个面板都显示版本、构建号和 Git 提交短哈希。

```text
dist/releases/<版本>/
  Host-<版本>.dmg
  Controller-<版本>.dmg
  mac-desktop-server
  install-macos-server.sh
  uninstall-macos-server.sh
  SHA256SUMS
```

双击 DMG，在访达窗口把左侧的 App 拖到右侧的「应用程序」。主机装好后叫 `MacDesktop Host.app`，控制端叫 `MacDesktop Controller.app`。首次启动后按 App 的指引授权。验证权限保留时，用相同签名身份的新版覆盖安装到同一个位置。

从改名前的版本（`Host.app`、`Controller.app`）升级时，拖入新版不会替换旧的 App。先把「应用程序」里的 `Host.app` 和 `Controller.app` 移到废纸篓，再拖入新版。主机发现 `/Applications` 或 `~/Applications` 里旧的 `Host.app` 还在时，会在「设置主机」窗口提示并提供「移到废纸篓」按钮；旧版还在运行时，先用「退出旧版主机」让它退出。bundle ID 和签名身份没变，屏幕录制和辅助功能不用重新授权。开机自动启动开着时，新版主机第一次启动会在新位置重新登记登录项。macOS 可能弹一次「已添加后台项目」通知，或者每月一次的录屏确认。DMG 背景图上的升级提示由 DKS-507 补上。当前版本沿用 Apple Development 签名。经浏览器下载后，Gatekeeper 可能阻止打开未公证的 App。

在产物目录运行 `shasum -a 256 -c SHA256SUMS` 可校验下载完整性。脚本会拒绝覆盖已有的同版本目录。CI 运行 `scripts/verify.sh --release-ci`，挂载两份 ad hoc 签名的 DMG，检查签名、版本和 WebRTC.framework 的加载路径。CI 在临时用户目录下执行发布包中的原始 Go 服务安装和卸载脚本，通过模拟的 `launchctl` 核对启动及重启调用。正常启动和真实 LaunchAgent 状态通过真机验证。

## 可选的 Mac mini Go 服务

用于局域网和本地开发。正式的 Go 服务和 coturn 部署在 EC2，参见 [部署文档](deploy.md)。

把通用 macOS 二进制和两个脚本放在同一目录，再登录 Mac mini 上需要运行 Go 服务的账号进行安装。

```bash
./install-macos-server.sh
launchctl print "gui/$(id -u)/com.dkeepersun.macdesktop.server"
```

安装脚本也可以接受二进制的路径，例如 `./install-macos-server.sh /path/to/mac-desktop-server`。全新安装默认监听 TCP 8080。把开发用 App 的地址指向 Mac mini 的局域网地址，例如 `http://192.168.1.23:8080`。主机可用启动参数 `-serverAddress` 覆盖地址，控制端可在设置中保存地址。

管理员、账号、设备凭证和设备登记保存在 `~/Library/Application Support/mac-desktop-server/data/`（LaunchAgent 的环境变量 `MAC_DESKTOP_DATA_DIR`，权限 `0700`）。Go 服务或 Mac mini 重启后，使用者仍用原来的邮箱和密码登录，主机和控制端用钥匙串里的设备凭证自动登记，不用重新登录。

安装脚本最后显示管理台的地址，例如 `http://192.168.1.23:8080/`。在浏览器打开它，用户名 `admin`、初始密码 `123qwe` 登录，先改密码，再给每个使用者创建账号（邮箱和初始密码）。使用者在主机和控制端的登录窗口用这个账号登录，App 里不能注册（ADR 0005）。改过 admin 的密码后，安装脚本不再提示初始密码。

早期版本装的 LaunchAgent 没有设置 `MAC_DESKTOP_DATA_DIR`，账号只存在内存里。用新版安装脚本升级时会补上默认数据目录。旧的账号在上次重启时就已丢失，升级后由管理员重新创建使用者，主机和控制端也要重新登录。已经把 `MAC_DESKTOP_DATA_DIR` 设成其他目录的安装，升级时继续用原目录。把它设成空字符串可以保留只用内存的开发配置，安装脚本会提示重启后账号会丢失。

脚本将二进制放进 `~/Library/Application Support/mac-desktop-server/`，通过当前账号的 `com.dkeepersun.macdesktop.server` LaunchAgent 在登录时启动并保持运行。标准输出和错误写到 `~/Library/Logs/mac-desktop-server.log`。

升级时用新版二进制再次执行安装脚本。脚本会替换二进制并重启现有 LaunchAgent，保留已有的启动参数和环境变量。如果新版无法开始监听，脚本会恢复旧版本。卸载时执行 `./uninstall-macos-server.sh`，两个脚本保持在同一目录。卸载会停止并移除 LaunchAgent 和二进制，保留日志和数据目录，再次安装时沿用原来的账号和设备。

## Developer ID 签名和公证（付费团队）

`scripts/package.sh` 把主机和控制端分别打成 DMG。DMG 用 Developer ID 签名，经过 Apple 公证并装订公证票据。用户下载后双击 DMG，把 App 拖进「应用程序」就能打开，不会出现「无法验证开发者」的提示，也不需要自己签名。

服务器端（Go 服务和 coturn）跑在 Linux 上，不需要 Apple 签名，部署方法见 [deploy.md](deploy.md)。

### 产物

```text
dist/<版本>/MacDesktop-Host-<版本>.dmg        主机（MacDesktop Host.app），装在被控的 Mac 上
dist/<版本>/MacDesktop-Controller-<版本>.dmg  控制端（MacDesktop Controller.app），装在操作的 Mac 上
dist/<版本>/SHA256SUMS
```

版本号取自 Xcode 工程的 `MARKETING_VERSION`。两个 App 版本必须一致。`dist/` 不进 Git。

### 一次性准备

以下几步只能由机主在 Apple 的网站和 Xcode 里完成。

1. **Apple Developer Program 付费会员**：团队 `Z55NXGS5PM` 需要是付费团队，每年 99 美元。免费的个人团队申请不到 Developer ID 证书。
2. **Developer ID Application 证书**：打开 Xcode > Settings > Accounts，选中团队，点 Manage Certificates，点 + 选择 Developer ID Application。需要 Account Holder 或 Admin 角色。证书会存进登录钥匙串。
3. **公证凭证**：先在 [account.apple.com](https://account.apple.com) 的「登录与安全」中创建一个 App 专用密码，然后在终端运行下面的命令，按提示粘贴这个密码。凭证存进钥匙串的 `mac-desktop-notary` 配置，以后不用再输。

```bash
xcrun notarytool store-credentials mac-desktop-notary --apple-id <你的 Apple ID> --team-id Z55NXGS5PM
```

如果要用别的配置名，运行脚本时设置 `NOTARY_PROFILE=<配置名>`。

### 发布一个版本

1. 在 Xcode 工程中把项目级的 `MARKETING_VERSION` 改成新版本号，同时把 `CURRENT_PROJECT_VERSION` 加一。脚本不会覆盖 `dist/` 下已经存在的同版本 DMG。
2. 在仓库根目录、Codex 沙盒以外运行：

```bash
scripts/package.sh
```

脚本先检查证书和公证凭证。缺哪一项，它会在开始构建之前报错，并给出补齐的办法。接着按顺序：

- 用 Release 配置归档两个 App，用 Developer ID 导出；
- 校验签名：团队、Developer ID 证书、Hardened Runtime，以及内嵌的 WebRTC.framework 已用本团队重新签名；
- 生成带「应用程序」快捷方式的 DMG，给 DMG 签名，提交公证并等待结果，然后装订票据；
- 用 Gatekeeper（`spctl`）检查 DMG 和其中的 App，结果都要显示 `source=Notarized Developer ID`。

公证一般需要几分钟。公证被拒时，脚本会打印 Apple 返回的日志，不产出任何 DMG。

不运行任何工具、只查看步骤：

```bash
scripts/package.sh --dry-run
```

### 本机试打包

没有 Developer ID 证书时，可以先用开发证书把整套流程跑一遍：

```bash
scripts/package.sh --development
```

产物在 `dist/<版本>-dev/`，用 Apple Development 签名，不提交公证。这种 DMG 只能用来检查打包流程，发到别的 Mac 下载后会被 Gatekeeper 拦下。

### 购买开发者计划后：持续屏幕采集授权

macOS 15 起，系统会定期（15.0 正式版起约每月一次）要求在本机重新确认用 ScreenCaptureKit 录屏的 App。提示弹在 Mac mini 上，无人值守时没人点，主机就采集不到画面。主机现在会把这个原因发给控制端显示（DKS-271），但不能替人确认。

Apple 为远程桌面类 App 提供受限 entitlement `com.apple.developer.persistent-content-capture`（Persistent Content Capture）。调研结论（2026-11，DKS-271）：

- 用途：Apple 文档说明它表示「VNC 类 App 需要持续的屏幕采集权限」，适用 macOS 14.4 及以后。Apple DTS 在开发者论坛里说这个例外是给屏幕共享 App 的。
- 条件：使用前必须提交 Apple 的「Persistent Content Capture Entitlement Request」表单，经 Apple 审批。受限 entitlement 要随 App ID 的描述文件下发，所以要付费的 Apple Developer Program 团队，免费的个人团队用不了。
- 效果未证实：Apple 没有正式说明获批后能否完全不再弹每月确认。论坛里有开发者报告有效，没有官方确认。
- 本单不申请。机主购买开发者计划后另开工单：提交申请表（说明主机是远程桌面的被控端），获批后在 developer.apple.com 给主机的 App ID 打开这项能力，在主机的 entitlements 文件里加这个键并重新生成描述文件，然后在 Mac mini 上验证一个多月不再弹出确认。新增 entitlement 是签名改动，不在没有审批的情况下提交。

参考：[Apple 文档：Persistent Content Capture](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.persistent-content-capture)、[开发者论坛：ScreenCaptureKit 与这个 entitlement](https://developer.apple.com/forums/thread/761641)、[TidBITS：Sequoia 改为每月确认](https://tidbits.com/2024/08/19/apple-reduces-excessive-sequoia-permission-requests-shifts-to-monthly)。

### 安装后用户仍要做的事

签名和公证解决的是「能不能打开」。屏幕录制、辅助功能和本地网络这些系统权限，任何安装包都无法预先授予，用户首次启动时仍要授权一次：

- 主机：屏幕录制、辅助功能、本地网络；
- 控制端：辅助功能（截获键盘）、本地网络。

两个 App 都有一键打开系统设置对应页面的按钮，并会检测授权结果。以后的版本只要继续用同一个团队的 Developer ID 签名、Bundle ID 不变，升级后已经授予的权限会保留。
