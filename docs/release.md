# 打包发布主机、控制端和 Go 服务

在有 Go、Xcode 和项目签名身份的 Mac 上，从仓库根目录、Codex 沙盒以外运行发布脚本：

```bash
scripts/release.sh
```

## 产物

```text
dist/releases/<版本>/
  MacDesktop-Host-<版本>.dmg                       主机，拖拽安装
  MacDesktop-Host-<版本>.pkg                       主机，安装器向导，装到 /Applications
  MacDesktop-Controller-<版本>.dmg                 控制端，拖拽安装
  MacDesktop-Controller-<版本>.pkg                 控制端，安装器向导
  MacDesktop-Server-<版本>-macos-universal.tar.gz  Go 服务，arm64 + x86_64 通用二进制
  MacDesktop-Server-<版本>-linux-amd64.tar.gz      Go 服务，Linux x86_64（EC2 部署用的就是它）
  MacDesktop-Server-<版本>-linux-arm64.tar.gz      Go 服务，Linux aarch64
  SHA256SUMS                                       上面 7 个文件的校验和
```

版本号取自 Xcode 工程的 `MARKETING_VERSION`，两个 App 必须一致。一次发布共用 UTC 构建时间（`YYYYMMDDHHmm`）作为构建号，两个 App、Go 服务的 `--version` 和服务端包里的 `VERSION` 都用它。「关于 MacDesktop Host」在主机菜单栏面板里，「关于 MacDesktop Controller」在控制端的 App 菜单里，两个面板都显示版本、构建号和 Git 提交短哈希。脚本拒绝覆盖已有的同版本目录，任何一步失败都不留下半成品。`dist/` 不进 Git。

在产物目录运行 `shasum -a 256 -c SHA256SUMS` 校验下载是否完整。

### 发到 GitHub Releases

tag 用 `v<版本>-<构建号>`，例如 `v0.1.0-202611291903`。脚本最后一行会打印这个 tag。Release 的资源就是产物目录里的 8 个文件，文件名不改。

## 签名和公证：两条路

脚本先在钥匙串里找项目团队（`DEVELOPMENT_TEAM`，当前 `Z55NXGS5PM`）的 **Developer ID Installer** 证书，按结果走两条路之一：

| | 有 Developer ID Installer 证书 | 没有（现在的情况） |
| -- | -- | -- |
| App | 用 Developer ID Application 证书签名（Hardened Runtime，带时间戳） | 用工程里的 Apple Development 签名 |
| DMG | `codesign` 签名，`notarytool` 公证，`stapler` 装订 | 不签名，不公证 |
| .pkg | `productsign` 签名，`notarytool` 公证，`stapler` 装订 | 不签名，不公证 |
| 检查 | Gatekeeper（`spctl`）确认 DMG 和 .pkg 都是 `Notarized Developer ID` | — |

- 有证书时，脚本在构建之前就检查 Developer ID Application 证书和公证凭证，缺一样就报错并说明怎么补，不构建任何东西。公证被拒时打印 Apple 返回的日志，不产出任何文件。
- 没有证书时，脚本打印一行 `release: no Developer ID Installer certificate for team …: the .pkg files are not signed and nothing is notarized`，照常产出全部文件。
- 公证凭证存在钥匙串的 keychain profile 里，名字默认 `mac-desktop-notary`，可以用环境变量 `NOTARY_PROFILE=<名字>` 换。仓库里不保存任何凭证。
- CI（`scripts/verify.sh --release-ci`）不碰钥匙串：App 用 ad hoc 签名，走「没有证书」这条路。

### 没签名的 .pkg 怎么打开

现在只有 Apple Development 证书，签不了 .pkg。经浏览器下载的 .pkg 第一次打开会被 Gatekeeper 拦下：

1. 双击 .pkg，看到「无法打开」的提示后点「完成」。
2. 打开「系统设置 › 隐私与安全性」，在「安全性」一栏找到这个安装包，点「仍要打开」，再确认一次。
3. 安装器打开后按向导装完。

DMG 里的 App 同理：第一次打开被拦下时，到同一个地方点「仍要打开」。换成 Developer ID Installer 证书以后，脚本会自动签名并公证，就不用这几步了。

### 首次换成 Developer ID 签名之后

Developer ID 和 Apple Development 是不同的签名身份。第一次装上 Developer ID 签名的主机后，Mac mini 上要重新授权一次**屏幕录制**和**辅助功能**（主机会引导，并能一键打开系统设置）。控制端也要重新授权辅助功能。以后的版本继续用同一个团队的 Developer ID 签名、Bundle ID 不变，升级后授权会保留。

### Developer ID 一次性准备

以下几步只能由 dk 在 Apple 的网站和 Xcode 里完成（DKS-523）。

1. **Apple Developer Program 付费会员**：团队 `Z55NXGS5PM` 需要是付费团队，每年 99 美元。免费的个人团队申请不到 Developer ID 证书。
2. **两张证书**：打开 Xcode > Settings > Accounts，选中团队，点 Manage Certificates，点 + 分别创建 **Developer ID Application**（签 App 和 DMG）和 **Developer ID Installer**（签 .pkg）。需要 Account Holder 或 Admin 角色。证书存进登录钥匙串。
3. **公证凭证**：先在 [account.apple.com](https://account.apple.com) 的「登录与安全」中创建一个 App 专用密码，然后在终端运行下面的命令，按提示粘贴这个密码。凭证存进钥匙串，以后不用再输。

```bash
xcrun notarytool store-credentials mac-desktop-notary --apple-id <你的 Apple ID> --team-id Z55NXGS5PM
```

## 自动更新用的 Sparkle

两个 App 都通过 SPM 链接 Sparkle 2（版本固定在 Xcode 工程里，当前 2.10.1；发布脚本用的 Sparkle 命令行工具必须是同一版本）。控制端（DKS-503）和主机（DKS-504）都已经启用自动更新。主机的 Info.plist 指向 `appcast-host.xml`，空闲 5 分钟后自己安装，见 `docs/ARCHITECTURE.md`「主机 App」。

- **公钥**：`macOS/Config/Updates.xcconfig` 里只有一行 `SPARKLE_PUBLIC_ED_KEY =`，两个 App 的 Info.plist 用它填 `SUPublicEDKey`。值为空时 App 不启动 updater。生成密钥并写入公钥由 dk 运行 DKS-502 的设置脚本完成。
- **去掉 XPC 服务、重签 Sparkle**：两个 App 都不用 App Sandbox，用不到 Sparkle 的 Installer、Downloader 两个 XPC 服务。两个 target 的最后一个构建阶段「Prepare embedded Sparkle」运行 `scripts/prepare-embedded-sparkle.sh`：删掉 `Sparkle.framework` 里的 `XPCServices`，再用这次构建的签名身份（`EXPANDED_CODE_SIGN_IDENTITY`，Developer ID、Apple Development 或 CI 的 ad hoc 都一样）和 Hardened Runtime 重签 `Autoupdate`、`Updater.app` 和 framework 本身，之后 Xcode 才签整个 App。Xcode 自己只重签嵌入的 framework，不碰里面的这两个辅助程序，所以这一步不能省。`scripts/release.sh` 的 `OTHER_CODE_SIGN_FLAGS=--timestamp` 也会传给这一步。`release.sh` 和 `verify.sh` 给 `xcodebuild` 设了单独的 `CFFIXED_USER_HOME`，Xcode 又把它当作 `HOME` 传给构建阶段；在这个 `HOME` 下钥匙串搜索列表里只有系统钥匙串，`codesign` 找不到证书（DKS-539）。所以这一步用登录用户真正的主目录运行 `codesign`，和 Xcode 自己签名时看到的钥匙串一致。
- **检查**：`scripts/check_app_bundle.py` 对每次构建检查 XPC 服务已经去掉；加 `--signed` 时再检查 `Autoupdate`、`Updater.app`、`Sparkle.framework` 和 App 是同一个签名者（团队和证书链，ad hoc 时都是 ad hoc），并且都开着 Hardened Runtime。`scripts/check_release.py`（`scripts/verify.sh --release-ci`）对 DMG 里的 App 做带 `--signed` 的检查。用真证书发布后，可以对产物再跑一次：`python3 scripts/check_app_bundle.py --signed "<挂载的 DMG>/MacDesktop Controller.app"`。

## 安装主机和控制端

两种安装包里是同一个已签名的 App，任选一种。主机装好后叫 `MacDesktop Host.app`，控制端叫 `MacDesktop Controller.app`。首次启动后按 App 的指引授权。

- **DMG**：双击打开，把左边的 App 拖到右边的「应用程序」。
- **.pkg**：双击打开安装器，按欢迎页、许可协议的向导装到「应用程序」。装好后 App 归当前登录的账号所有（和拖拽安装一样），以后主机和控制端的自动更新不需要管理员密码。App 正在运行时，安装器会弹窗请你先退出，然后停止安装、不做任何改动；退出 App 后重新打开安装包即可。安装器不会强行关掉 App，也不做登录项、系统权限这类需要 root 的事，这些都由 App 自己引导。

### 从改名前的版本升级

改名前的 App 叫 `Host.app`、`Controller.app`。拖入或安装新版不会替换它们，所以 DMG 背景图和 .pkg 的欢迎页上都写着：**先把「应用程序」里旧的 `Host.app` 和 `Controller.app` 移到废纸篓，再安装新版。**

主机发现 `/Applications` 或 `~/Applications` 里旧的 `Host.app` 还在时，也会在「设置主机」窗口提示并提供「移到废纸篓」按钮；旧版还在运行时，先用「退出旧版主机」让它退出。bundle ID 和签名身份没变时，屏幕录制和辅助功能不用重新授权。开机自动启动开着时，新版主机第一次启动会在新位置重新登记登录项。macOS 可能弹一次「已添加后台项目」通知，或者每月一次的录屏确认。

## Go 服务安装包

三个 `MacDesktop-Server-<版本>-<平台>.tar.gz` 解压后都是一个同名目录：

```text
MacDesktop-Server-<版本>-<平台>/
  bin/mac-desktop-server   可以直接运行，支持 --help 和 --version（只打印「<版本> (<构建号>)」）
  install.sh               一条命令装好并开机自启
  uninstall.sh             停止并移除服务，保留数据
  README.md                直接运行、安装、升级、卸载、回滚，数据目录在哪
  VERSION                  <版本> (<构建号>)
  LICENSE
```

- **macos-universal**：`install.sh` 就是 `scripts/install-macos-server.sh`，用当前账号的 LaunchAgent 运行，见下一节。
- **linux-amd64 / linux-arm64**：`install.sh` 就是 `deploy/install.sh`，用 systemd 运行 Go 服务、coturn 和证书续期，包里还有它用到的 systemd 单元、配置模板和脚本。EC2 部署用 linux-amd64 包，见 [deploy.md](deploy.md)。包里不带 coturn 和 lego 的二进制：TURN 依赖会在安装时从源码编译，lego 按机器架构下载官方发行包，两者都核对固定的 SHA-256（来源和校验和见 DKS-507）。arm64 的 coturn 编译还没在真机上验证过。

`scripts/build-server-package.sh <版本> <构建号> <输出目录> <平台>...` 单独打这些包，`scripts/release.sh` 和 `scripts/build-deploy-bundle.sh` 都调用它。

## 可选的 Mac mini Go 服务

用于局域网和本地开发。正式的 Go 服务和 coturn 部署在 EC2，参见 [部署文档](deploy.md)。

解压 `MacDesktop-Server-<版本>-macos-universal.tar.gz`，登录 Mac mini 上需要运行 Go 服务的账号，在解压出的目录里安装：

```bash
./install.sh
launchctl print "gui/$(id -u)/com.dkeepersun.macdesktop.server"
```

安装脚本也可以接受二进制的路径，例如 `./install.sh /path/to/mac-desktop-server`；在仓库里可以直接运行 `scripts/install-macos-server.sh <二进制>`。全新安装默认监听 TCP 8080。把开发用 App 的地址指向 Mac mini 的局域网地址，例如 `http://192.168.1.23:8080`。主机可用启动参数 `-serverAddress` 覆盖地址，控制端可在设置中保存地址。

管理员、账号、设备凭证和设备登记保存在 `~/Library/Application Support/mac-desktop-server/data/`（LaunchAgent 的环境变量 `MAC_DESKTOP_DATA_DIR`，权限 `0700`）。Go 服务或 Mac mini 重启后，使用者仍用原来的邮箱和密码登录，主机和控制端用钥匙串里的设备凭证自动登记，不用重新登录。

安装脚本最后显示管理台的地址，例如 `http://192.168.1.23:8080/`。在浏览器打开它，用户名 `admin`、初始密码 `123qwe` 登录，先改密码，再给每个使用者创建账号（邮箱和初始密码）。使用者在主机和控制端的登录窗口用这个账号登录，App 里不能注册（ADR 0005）。改过 admin 的密码后，安装脚本不再提示初始密码。

早期版本装的 LaunchAgent 没有设置 `MAC_DESKTOP_DATA_DIR`，账号只存在内存里。用新版安装脚本升级时会补上默认数据目录。旧的账号在上次重启时就已丢失，升级后由管理员重新创建使用者，主机和控制端也要重新登录。已经把 `MAC_DESKTOP_DATA_DIR` 设成其他目录的安装，升级时继续用原目录。把它设成空字符串可以保留只用内存的开发配置，安装脚本会提示重启后账号会丢失。

脚本将二进制放进 `~/Library/Application Support/mac-desktop-server/`，通过当前账号的 `com.dkeepersun.macdesktop.server` LaunchAgent 在登录时启动并保持运行。标准输出和错误写到 `~/Library/Logs/mac-desktop-server.log`。

升级时解压新版的包，在新目录里再运行 `./install.sh`。脚本会替换二进制并重启现有 LaunchAgent，保留已有的启动参数和环境变量。如果新版无法开始监听，脚本会恢复旧版本。回滚就是在上一版解压出的目录里再运行一次 `./install.sh`。卸载时运行 `./uninstall.sh`。卸载会停止并移除 LaunchAgent 和二进制，保留日志和数据目录，再次安装时沿用原来的账号和设备。

## 仓库内验证

`scripts/verify.sh` 的「Packaging checks」用假的 `xcodebuild`、`security`、`codesign`、`hdiutil`、`pkgbuild`、`productbuild`、`productsign`、`notarytool`、`stapler`、`spctl` 跑发布脚本（`scripts/test_release.py`、`scripts/test_package.py`），覆盖文件名、DMG 和 .pkg 的内容、两条签名路径、公证失败和 Gatekeeper 拒绝；.pkg 的 preinstall 和 postinstall 用假的 `stat`、`pgrep`、`chown` 真跑一遍。三个服务端包用真的 Go 工具链构建，检查目录结构、Linux 二进制的架构，并运行 macOS 二进制的 `--version`。

CI 运行 `scripts/verify.sh --release-ci`：真正构建两个 ad hoc 签名的 App 和全部产物，然后由 `scripts/check_release.py` 用真的工具检查：挂载 DMG 核对签名、版本和 WebRTC.framework 的加载路径；用 `pkgutil --expand-full` 展开 .pkg，核对装到 `/Applications`、不可重定位、没有签名、postinstall 用 `stat -f %Su /dev/console` 改所有者，以及包里的 App 和 DMG 里的是同一个（CDHash 相同）；解压三个服务端包，用 `file` 检查 Linux 二进制的架构，运行 macOS 二进制的 `--version`，并在临时用户目录下用模拟的 `launchctl` 执行包里的安装、升级和卸载脚本。真正的 LaunchAgent、Installer 安装和签名公证要在真机上验证。

## 购买开发者计划后：持续屏幕采集授权

macOS 15 起，系统会定期（15.0 正式版起约每月一次）要求在本机重新确认用 ScreenCaptureKit 录屏的 App。提示弹在 Mac mini 上，无人值守时没人点，主机就采集不到画面。主机现在会把这个原因发给控制端显示（DKS-271），但不能替人确认。

Apple 为远程桌面类 App 提供受限 entitlement `com.apple.developer.persistent-content-capture`（Persistent Content Capture）。调研结论（2026-11，DKS-271）：

- 用途：Apple 文档说明它表示「VNC 类 App 需要持续的屏幕采集权限」，适用 macOS 14.4 及以后。Apple DTS 在开发者论坛里说这个例外是给屏幕共享 App 的。
- 条件：使用前必须提交 Apple 的「Persistent Content Capture Entitlement Request」表单，经 Apple 审批。受限 entitlement 要随 App ID 的描述文件下发，所以要付费的 Apple Developer Program 团队，免费的个人团队用不了。
- 效果未证实：Apple 没有正式说明获批后能否完全不再弹每月确认。论坛里有开发者报告有效，没有官方确认。
- 本单不申请。dk 购买开发者计划后另开工单：提交申请表（说明主机是远程桌面的被控端），获批后在 developer.apple.com 给主机的 App ID 打开这项能力，在主机的 entitlements 文件里加这个键并重新生成描述文件，然后在 Mac mini 上验证一个多月不再弹出确认。新增 entitlement 是签名改动，不在没有审批的情况下提交。

参考：[Apple 文档：Persistent Content Capture](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.persistent-content-capture)、[开发者论坛：ScreenCaptureKit 与这个 entitlement](https://developer.apple.com/forums/thread/761641)、[TidBITS：Sequoia 改为每月确认](https://tidbits.com/2024/08/19/apple-reduces-excessive-sequoia-permission-requests-shifts-to-monthly)。

## 安装后用户仍要做的事

签名和公证解决的是「能不能打开」。屏幕录制、辅助功能和本地网络这些系统权限，任何安装包都无法预先授予，用户首次启动时仍要授权一次：

- 主机：屏幕录制、辅助功能、本地网络；
- 控制端：辅助功能（截获键盘）、本地网络。

两个 App 都有一键打开系统设置对应页面的按钮，并会检测授权结果。以后的版本只要继续用同一个团队的 Developer ID 签名、Bundle ID 不变，升级后已经授予的权限会保留。
