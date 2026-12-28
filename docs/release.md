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
  MacDesktop-Host-<版本>-<构建号>.zip              主机的更新包，Sparkle 自动更新时下载
  MacDesktop-Controller-<版本>.dmg                 控制端，拖拽安装
  MacDesktop-Controller-<版本>.pkg                 控制端，安装器向导
  MacDesktop-Controller-<版本>-<构建号>.zip        控制端的更新包
  MacDesktop-Server-<版本>-macos-universal.tar.gz  Go 服务，arm64 + x86_64 通用二进制
  MacDesktop-Server-<版本>-linux-amd64.tar.gz      Go 服务，Linux x86_64（EC2 部署用的就是它）
  MacDesktop-Server-<版本>-linux-arm64.tar.gz      Go 服务，Linux aarch64
  appcast-host.xml                                 主机的更新清单（有 EdDSA 私钥时才有）
  appcast-controller.xml                           控制端的更新清单（同上）
  SHA256SUMS                                       上面其他文件的校验和
```

版本号取自 Xcode 工程的 `MARKETING_VERSION`，两个 App 必须一致。一次发布共用 UTC 构建时间（`YYYYMMDDHHmm`）作为构建号，两个 App、Go 服务的 `--version` 和服务端包里的 `VERSION` 都用它。「关于 MacDesktop Host」在主机菜单栏面板里，「关于 MacDesktop Controller」在控制端的 App 菜单里，两个面板都显示版本、构建号和 Git 提交短哈希。脚本拒绝覆盖已有的同版本目录，任何一步失败都不留下半成品。`dist/` 不进 Git。

DMG、.pkg 和更新包里是同一个签好名的 App。更新包用 `ditto -c -k --sequesterRsrc --keepParent` 打包（Sparkle 文档推荐的写法），解开就是 `MacDesktop Host.app` 或 `MacDesktop Controller.app` 本身。

在产物目录运行 `shasum -a 256 -c SHA256SUMS` 校验下载是否完整。

### 发到 GitHub Releases

`scripts/release.sh --publish` 构建完直接发布，见下一节「自动更新的发布」。tag 用 `v<版本>-<构建号>`，例如 `v0.1.0-202611291903`，标题用 `<版本>（<构建号>）`。Release 的资源就是产物目录里的 12 个文件，文件名不改。

## 自动更新的发布

主机和控制端用 Sparkle 2 自动更新（ADR 0007）。App 每 24 小时读一次最新 Release 里的更新清单（appcast），发现构建号更大的版本就下载对应的更新包：主机在没有**会话**、空闲 5 分钟后安装并重启，控制端在退出时安装。更新包和 appcast 都要用 EdDSA 私钥签名，App 只认 `macOS/Config/Updates.xcconfig` 里那个公钥签的更新。

### 首次设置（dk 本人，只做一次）

生成私钥是创建凭证，只能由 dk 在发布用的那台 Mac 上自己运行（DKS-505 第 1 步）：

```bash
scripts/setup-update-signing.sh
```

1. 脚本下载固定版本的 Sparkle 命令行工具（见下文），在**登录钥匙串**里生成 EdDSA 私钥（钥匙串里叫「Private key for signing Sparkle updates」，账户 `com.dkeepersun.macdesktop`）。macOS 弹窗问是否允许 `generate_keys` 访问钥匙串时，点「允许」。钥匙串里这个账户已经有私钥时不重新生成。
   - 账户是本项目专属的，不用 Sparkle 默认的 `ed25519`：那个账户是这台 Mac 上所有 Sparkle 项目共用的，别的项目的私钥不会被误用到这里。`setup-update-signing.sh` 和 `release.sh` 调用 `generate_keys`、`generate_appcast`、`sign_update` 时都带 `--account com.dkeepersun.macdesktop`；自己手动用这些工具时也要带上。
2. 脚本把公钥写进 `macOS/Config/Updates.xcconfig` 的 `SPARKLE_PUBLIC_ED_KEY = …` 这一行，其他行不动。公钥里有 `//` 时（大约每 100 把有 1 把），文件里写成 `/$()/`：Xcode 把 xcconfig 里的 `//` 当成注释的开头，原样写会把公钥截断；`$()` 是空的构建设置，构建时 `/$()/` 还原成 `//`。不要手动把它改回 `//`。把这一行的改动提交并推送，之后构建的 App 才认这个密钥签的更新：

   ```bash
   git add macOS/Config/Updates.xcconfig && git commit -m "写入 Sparkle 更新签名公钥" && git push
   ```

3. **马上离线备份私钥**（见「私钥的备份和恢复」）。

另外，发布用的 Mac 上要装好 GitHub CLI 并登录一次：`gh auth login`（账号要能在 `dkeepersun/MacDesktop` 建 Release）。

### 每次发布

在仓库根目录、`main` 的最新提交上（已推到 GitHub、工作区干净）选择一种方式运行。下面这条命令用上一个 tag 以来的提交标题生成发行说明。

```bash
scripts/release.sh --publish
```

如果要用自己写的 Markdown 作为发行说明，运行下面的命令。

```bash
scripts/release.sh --publish --notes ~/macdesktop-notes.md
```

发行说明文件要放在仓库外面（例如 `~/` 下）：放在仓库里，它就是一个未跟踪的文件，会被「工作区干净」的检查拦下。

仓库里已经有 2026-11-29 的预发布 tag `v0.1.0-202611291903`，所以第一个自动更新版本不加 `--notes` 时，发行说明会列出它以来的全部提交标题（几十条）。想要简短的说明就用 `--notes`。

第一次发布时，两个 App 构建完以后，macOS 可能会分别询问 `generate_appcast` 和 `sign_update` 能否使用钥匙串里的「Private key for signing Sparkle updates」（私钥是 `generate_keys` 建的，别的程序读它要你同意）：输入登录密码，点「始终允许」。脚本停在那里等你点，所以第一次发布时别走开；点「拒绝」时这次发布失败，不会上传任何东西。点过「始终允许」，同一版本的 Sparkle 工具一般不会再问。

脚本按顺序做这些事：

1. **构建前检查**，缺哪项就报错并说明怎么补，不构建任何东西：Sparkle 工具能取到；登录钥匙串里有本项目账户的 EdDSA 私钥；它的公钥和 `Updates.xcconfig` 里的一致；`gh` 已登录；工作区没有未提交的改动或未跟踪的文件；HEAD 已经在 GitHub 上；tag `v<版本>-<构建号>` 还不存在。签名和公证的检查（上一节）照旧。
2. **发行说明**：给了 `--notes` 就用这个文件；没给时先从 GitHub 取回 tag，用上一个 `v*` tag 到 HEAD 的提交标题生成，例如「v0.1.0-202611291903 以来的变更：」加一串 `- <提交标题>`。第一次发布没有上一个 tag 时，写「首个自动更新版本，提交 <短哈希>。」。同一份说明既是 Release 的正文，也签名嵌进两个 appcast（Sparkle 显示为 Markdown）。
3. **构建和打包**：和不加 `--publish` 时一样，另外打两个更新包。
4. **生成 appcast**：`generate_appcast --account com.dkeepersun.macdesktop --maximum-deltas 0 --embed-release-notes --download-url-prefix https://github.com/dkeepersun/MacDesktop/releases/download/v<版本>-<构建号>/`，不生成增量包。因为 App 设了 `SURequireSignedFeed`，`generate_appcast` 会给 appcast 本身签名，嵌进去的发行说明也在签名范围内。然后 `scripts/check_appcast.py` 检查 `sparkle:version` 是构建号、`sparkle:shortVersionString` 是版本、下载地址和长度对得上、更新包和 appcast 都有签名，再用 `sign_update --verify` 验一遍。任何一项不对就停下，不留产物。
5. **发布**：核对产物目录正好是那 12 个文件，用 `gh release create v<版本>-<构建号> --draft` 建草稿并上传，全部传完后 `gh release edit --draft=false --latest` 发布，tag 这时才建在当前提交上。最后打印 Release 的地址。

不加 `--publish` 时：有私钥就照样生成并检查 appcast（发行说明只看本地已有的 tag），不碰 GitHub；**没有私钥时跳过 appcast，打印一行提示，照常出 DMG、.pkg 和 zip，不报错**。`--ci` 不读钥匙串、不下载 Sparkle 工具、不生成 appcast。

### 出错时怎么办

| 提示 | 怎么办 |
| -- | -- |
| 登录钥匙串里没有本项目（账户 `com.dkeepersun.macdesktop`）的 Sparkle EdDSA 私钥 | 第一次发布时运行 `scripts/setup-update-signing.sh`。换了发布用的 Mac 时参照「私钥的备份和恢复」导入备份 |
| 读不了登录钥匙串里本项目（账户 `com.dkeepersun.macdesktop`）的 Sparkle EdDSA 私钥 | 不是没有私钥，是钥匙串被锁或拒绝了访问（后面附有 `generate_keys` 的原话）。先解锁登录钥匙串；弹窗问 `generate_keys` 能否访问时，输入登录密码并点「始终允许」；还不行就在「钥匙串访问」里把登录钥匙串锁上再解锁，然后重试。`release.sh` 和 `setup-update-signing.sh` 这时都停下，不构建、不生成也不导入私钥（DKS-680） |
| `SPARKLE_PUBLIC_ED_KEY` 和钥匙串里的私钥不配对 | 运行 `scripts/setup-update-signing.sh`，它会说明是该写入公钥，还是钥匙串里是另一把私钥、该导入备份 |
| gh 没有登录 GitHub | `gh auth login`，然后重新运行 |
| 工作区有未提交的改动 | 提交或清理掉列出的文件，发布只能从干净的提交构建。列出的是本机工具自己的文件（不属于项目）时不要删，把它的路径加进 `.git/info/exclude`（只对本机生效），或者加进 `.gitignore` 并提交 |
| HEAD 还不在 GitHub 上 | `git push` |
| tag 已存在 | 构建号精确到分钟，等一分钟再运行；或者确认这个 tag 是误建的，删掉后重试 |
| `release already exists: dist/releases/<版本>` | 同一个版本已经在本地打过包。确认不要了就删掉这个目录再运行 |
| appcast 版本、下载地址或签名不对 | 不会发布。最常见的原因是 App 里的公钥和私钥不配对（`generate_appcast` 这时不报错，只是不签）：先运行 `scripts/setup-update-signing.sh` 检查 |
| 上传没有完成，Release 还是草稿 | 草稿对 App 不可见。复制脚本输出的 `gh release upload` 命令补传，再运行输出的 `gh release edit` 命令发布。也可以用脚本输出的 `gh release delete` 命令删除草稿，删掉对应的本地产物目录后重新发布 |
| 取不到 Sparkle 的命令行工具 | 网络问题，脚本已经重试过 3 次。稍后再运行；下载成功一次后缓存在 `.cache/downloads/`，以后不用联网 |

发布后，在 Release 页面确认有 12 个文件，并用浏览器打开 `https://github.com/dkeepersun/MacDesktop/releases/latest/download/appcast-host.xml`，确认里面的 `sparkle:version` 是这次的构建号。真机上的更新验收见 DKS-505。

### 私钥的备份和恢复

私钥只在发布用那台 Mac 的登录钥匙串里。丢了它，已经装好的主机和控制端就认不出新版本，只能让每台**设备**手动重装一次（最晚在换 Developer ID 那次）。泄露了，拿到它的人可以给所有装好的 App 推送更新。

建议直接导出到加密的 U 盘。把下面的 `<加密 U 盘>` 换成实际的卷名。

```bash
scripts/setup-update-signing.sh --export "/Volumes/<加密 U 盘>/macdesktop-update-key.txt"
```

也可以先导出到主目录（在 iCloud 同步范围之外），再存进密码管理器。

```bash
scripts/setup-update-signing.sh --export ~/macdesktop-update-key.txt
```

两种方式都用 Sparkle 的 `generate_keys` 为账户 `com.dkeepersun.macdesktop` 导出备份（`-x`）。导出的文件从创建起就只有自己能读（脚本先设 `umask 077`，最后权限 600），脚本不会覆盖已有的文件。

**不要导出到 iCloud Drive、桌面或「文稿」目录里**。打开了「桌面与文稿」同步时，这些位置的文件会被传到 iCloud，删掉以后还会在「最近删除」里留 30 天。备份在密码管理器存好后，立即删除 Mac 上的临时副本。私钥备份不能进仓库。

换一台 Mac 发布时，在新 Mac 上恢复。把下面的路径换成备份文件的实际路径。

```bash
scripts/setup-update-signing.sh --import "/Volumes/<加密 U 盘>/macdesktop-update-key.txt"
```

这条命令用 Sparkle 的 `generate_keys` 将备份导入账户 `com.dkeepersun.macdesktop`（`-f`）。

新 Mac 的钥匙串里这个账户已经有另一把私钥时，脚本不导入，先在「钥匙串访问」里删掉「Private key for signing Sparkle updates」（账户 `com.dkeepersun.macdesktop`）再运行。导入后脚本核对公钥和仓库里的一致。

### Sparkle 命令行工具

`generate_keys`、`generate_appcast`、`sign_update` 来自 App 链接的同一个 Sparkle 发布包：SwiftPM 下载的 `Sparkle-for-Swift-Package-Manager.zip`（当前 2.10.1），SHA-256 就是那个版本 `Package.swift` 里的 checksum。`scripts/sparkle_tools.py` 经 `scripts/cached_download.py` 下载（缓存在 `.cache/downloads/`，失败重试 3 次，SHA-256 不对就报错），每次运行解到临时目录，不依赖本机另装的 Sparkle。升级 Sparkle 时同时改 Xcode 工程和 `scripts/sparkle_tools.py` 的版本和 SHA-256，`scripts/test_update_signing.py` 检查两边一致。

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
- 公证凭证存在钥匙串的 keychain profile 里，名字默认 `mac-desktop-notary`。把环境变量 `NOTARY_PROFILE` 设为其他 profile 的名字即可切换。仓库里不保存任何凭证。
- CI（`scripts/verify.sh --release-ci`）不碰钥匙串：App 用 ad hoc 签名，走「没有证书」这条路。
- 三种签名下发布包里的代码都不带调试权限 `com.apple.security.get-task-allow`（DKS-646）。Xcode 用 Apple Development 或 ad hoc 签名时默认会加上它（`CODE_SIGN_INJECT_BASE_ENTITLEMENTS`），带着它公证会被拒，本机其他进程也能挂调试器到主机上、借用它的屏幕录制和辅助功能授权。所以工程的 Release 配置设了 `CODE_SIGN_INJECT_BASE_ENTITLEMENTS = NO`，Debug 不变，本地调试照常能挂调试器。`release.sh` 每构建完一个 App 就用 `scripts/check_app_bundle.py --debug-entitlements` 检查 App 和里面每一段代码（Sparkle 的 `Autoupdate`、`Updater.app`、framework 本身，WebRTC.framework），有一个带这个权限就报错，不打包。去掉这个权限不改变指定要求（designated requirement），已有的屏幕录制和辅助功能授权照样有效。

### 没公证的安装包怎么打开

Developer ID 暂缓（dk 2026-12-14 决定，DKS-523）：现在只在自己的几台 Mac 上用，不买付费开发者计划，发布包继续走上表「没有证书」那条路。免费的个人团队申请不到 Developer ID 证书，也用不了公证，自签名证书同样过不了 Gatekeeper，所以经浏览器下载的 DMG 和 .pkg 在**每台 Mac 第一次打开时**都要手动放行一次。放行以后就一直能用。Sparkle 装更新时会处理隔离属性（[调研](research/macos-auto-update.md)），自动更新的版本应该不会再被拦，DKS-505 真机验收时确认。

**.pkg**：

1. 双击 .pkg，看到「无法打开」的提示后点「完成」。
2. 打开「系统设置 › 隐私与安全性」，在「安全性」一栏找到这个安装包，点「仍要打开」，再确认一次。
3. 安装器打开后按向导装完。

**DMG**：先把 App 拖进「应用程序」，再用下面任一种方法放行：

- 双击打开 App，被拦下时点「完成」，到同一个地方点「仍要打开」。macOS 15 起，在访达里按住 Control 点按打开已经绕不过去。
- 在终端去掉**装好的 App** 的隔离属性。别对挂载着的 DMG 运行：DMG 卷是只读的，会报 `Read-only file system`。

```bash
xattr -dr com.apple.quarantine "/Applications/MacDesktop Host.app"
```

```bash
xattr -dr com.apple.quarantine "/Applications/MacDesktop Controller.app"
```

用 `curl` 下载的文件不带隔离属性，不会被拦。

以后要给别人用时再做 DKS-523：换成 Developer ID 证书以后，脚本会自动签名并公证，就不用这几步了。

### 首次换成 Developer ID 签名之后

Developer ID 和 Apple Development 是不同的签名身份。第一次装上 Developer ID 签名的主机后，Mac mini 上要重新授权一次**屏幕录制**和**辅助功能**（主机会引导，并能一键打开系统设置）。控制端也要重新授权辅助功能。以后的版本继续用同一个团队的 Developer ID 签名、Bundle ID 不变，升级后授权会保留。

### Developer ID 一次性准备

以下几步只能由 dk 在 Apple 的网站和 Xcode 里完成（DKS-523，2026-12-14 起暂缓）。

1. **Apple Developer Program 付费会员**：团队 `Z55NXGS5PM` 需要是付费团队，每年 99 美元。免费的个人团队申请不到 Developer ID 证书。
2. **两张证书**：打开 Xcode > Settings > Accounts，选中团队，点 Manage Certificates，点 + 分别创建 **Developer ID Application**（签 App 和 DMG）和 **Developer ID Installer**（签 .pkg）。需要 Account Holder 或 Admin 角色。证书存进登录钥匙串。
3. **公证凭证**：先在 [account.apple.com](https://account.apple.com) 的「登录与安全」中创建一个 App 专用密码。把下面的 `you@example.com` 换成你的 Apple ID，在终端运行命令，再按提示粘贴这个密码。凭证存进钥匙串，以后不用再输。

```bash
xcrun notarytool store-credentials mac-desktop-notary --apple-id you@example.com --team-id Z55NXGS5PM
```

## 自动更新用的 Sparkle

两个 App 都通过 SPM 链接 Sparkle 2（版本固定在 Xcode 工程里，当前 2.10.1；发布脚本用的 Sparkle 命令行工具必须是同一版本）。控制端（DKS-503）和主机（DKS-504）都已经启用自动更新。主机的 Info.plist 指向 `appcast-host.xml`，空闲 5 分钟后自己安装，见 `docs/ARCHITECTURE.md`「主机 App」。

- **公钥**：`macOS/Config/Updates.xcconfig` 里只有一行 `SPARKLE_PUBLIC_ED_KEY =`，两个 App 的 Info.plist 用它填 `SUPublicEDKey`。值为空时 App 不启动 updater。公钥里的 `//` 写成 `/$()/`（xcconfig 的 `//` 是注释）；`release.sh` 用 `xcodebuild -showBuildSettings` 读出的值和钥匙串里的私钥比对，也就是 App 里实际会有的公钥。生成密钥并写入公钥由 dk 运行 `scripts/setup-update-signing.sh` 完成，见「自动更新的发布」。
- **去掉 XPC 服务、重签 Sparkle**：两个 App 都不用 App Sandbox，用不到 Sparkle 的 Installer、Downloader 两个 XPC 服务。两个 target 的最后一个构建阶段「Prepare embedded Sparkle」运行 `scripts/prepare-embedded-sparkle.sh`：删掉 `Sparkle.framework` 里的 `XPCServices`，再用这次构建的签名身份（`EXPANDED_CODE_SIGN_IDENTITY`，Developer ID、Apple Development 或 CI 的 ad hoc 都一样）和 Hardened Runtime 重签 `Autoupdate`、`Updater.app` 和 framework 本身，之后 Xcode 才签整个 App。Xcode 自己只重签嵌入的 framework，不碰里面的这两个辅助程序，所以这一步不能省。`scripts/release.sh` 的 `OTHER_CODE_SIGN_FLAGS=--timestamp` 也会传给这一步。`release.sh` 和 `verify.sh` 给 `xcodebuild` 设了单独的 `CFFIXED_USER_HOME`，Xcode 又把它当作 `HOME` 传给构建阶段；在这个 `HOME` 下钥匙串搜索列表里只有系统钥匙串，`codesign` 找不到证书（DKS-539）。所以这一步用登录用户真正的主目录运行 `codesign`，和 Xcode 自己签名时看到的钥匙串一致。
- **检查**：`scripts/check_app_bundle.py` 对每次构建检查 XPC 服务已经去掉；加 `--signed` 时再检查 `Autoupdate`、`Updater.app`、`Sparkle.framework` 和 App 是同一个签名者（团队和证书链，ad hoc 时都是 ad hoc），并且都开着 Hardened Runtime，App 里任何代码都不带 `get-task-allow`。`scripts/check_release.py`（`scripts/verify.sh --release-ci`）对 DMG 里的 App 做带 `--signed` 的检查。用真证书发布后，可以对产物再跑一次：`python3 scripts/check_app_bundle.py --signed "<挂载的 DMG>/MacDesktop Controller.app"`。

## 安装主机和控制端

两种安装包里是同一个已签名的 App，任选一种。主机装好后叫 `MacDesktop Host.app`，控制端叫 `MacDesktop Controller.app`。首次启动后按 App 的指引授权。

- **DMG**：双击打开，把左边的 App 拖到右边的「应用程序」。
- **.pkg**：双击打开安装器，按欢迎页、许可协议的向导装到「应用程序」。装好后 App 归当前登录的账号所有（和拖拽安装一样），以后主机和控制端的自动更新不需要管理员密码。App 正在运行时，安装器会弹窗请你先退出，然后停止安装、不做任何改动；退出 App 后重新打开安装包即可。安装器不会强行关掉 App，也不做登录项、系统权限这类需要 root 的事，这些都由 App 自己引导。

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

安装脚本也可以接受二进制的路径。例如在解压出的目录里运行 `./install.sh "/path/to/mac-desktop-server"`，或在仓库根目录运行 `scripts/install-macos-server.sh "/path/to/mac-desktop-server"`。把示例路径换成二进制的实际路径。全新安装默认监听 TCP 8080。把开发用 App 的地址指向 Mac mini 的局域网地址，例如 `http://192.168.1.23:8080`。主机可用启动参数 `-serverAddress` 覆盖地址，控制端可在设置中保存地址。

管理员、账号、设备凭证和设备登记保存在 `~/Library/Application Support/mac-desktop-server/data/`（LaunchAgent 的环境变量 `MAC_DESKTOP_DATA_DIR`，权限 `0700`）。Go 服务或 Mac mini 重启后，使用者仍用原来的邮箱和密码登录，主机和控制端用钥匙串里的设备凭证自动登记，不用重新登录。

安装脚本最后显示管理台的地址，例如 `http://192.168.1.23:8080/`。在浏览器打开它，用户名 `admin`、初始密码 `123qwe` 登录，先改密码，再给每个使用者创建账号（邮箱和初始密码）。使用者在主机和控制端的登录窗口用这个账号登录，App 里不能注册（ADR 0005）。改过 admin 的密码后，安装脚本不再提示初始密码。

早期版本装的 LaunchAgent 没有设置 `MAC_DESKTOP_DATA_DIR`，账号只存在内存里。用新版安装脚本升级时会补上默认数据目录。旧的账号在上次重启时就已丢失，升级后由管理员重新创建使用者，主机和控制端也要重新登录。已经把 `MAC_DESKTOP_DATA_DIR` 设成其他目录的安装，升级时继续用原目录。把它设成空字符串可以保留只用内存的开发配置，安装脚本会提示重启后账号会丢失。

脚本将二进制放进 `~/Library/Application Support/mac-desktop-server/`，通过当前账号的 `com.dkeepersun.macdesktop.server` LaunchAgent 在登录时启动并保持运行。标准输出和错误写到 `~/Library/Logs/mac-desktop-server.log`。

升级时解压新版的包，在新目录里再运行 `./install.sh`。脚本会替换二进制并重启现有 LaunchAgent，保留已有的启动参数和环境变量。如果新版无法开始监听，脚本会恢复旧版本。回滚就是在上一版解压出的目录里再运行一次 `./install.sh`。卸载时运行 `./uninstall.sh`。卸载会停止并移除 LaunchAgent 和二进制，保留日志和数据目录，再次安装时沿用原来的账号和设备。

## 仓库内验证

`scripts/verify.sh` 的「Packaging checks」用假的 `xcodebuild`、`security`、`codesign`、`hdiutil`、`pkgbuild`、`productbuild`、`productsign`、`notarytool`、`stapler`、`spctl` 跑发布脚本（`scripts/test_release.py`、`scripts/test_package.py`），覆盖文件名、DMG 和 .pkg 的内容、两条签名路径、公证失败和 Gatekeeper 拒绝；自动更新的部分用假的 Sparkle 工具（`generate_keys` 的「钥匙串」是测试临时目录里的一个文件）、假的 `gh` 和 `git` 覆盖：更新包和 appcast 的文件名和内容、tag 和标题、`--publish` 上传的文件清单、构建前的各项检查、没有私钥时照常出 DMG，以及 `scripts/check_appcast.py` 对一份真 `generate_appcast` 2.10.1 输出（用一次性测试密钥签的，`scripts/fixtures/sparkle-2.10.1-appcast.xml`）的检查。`scripts/test_update_signing.py` 用同样的假钥匙串和 `Updates.xcconfig` 副本跑设置脚本，并检查 Sparkle 工具的版本和 Xcode 工程一致、SHA-256 不对时报错；.pkg 的 preinstall 和 postinstall 用假的 `stat`、`pgrep`、`chown` 真跑一遍。三个服务端包用真的 Go 工具链构建，检查目录结构、Linux 二进制的架构，并运行 macOS 二进制的 `--version`。

CI 运行 `scripts/verify.sh --release-ci`：真正构建两个 ad hoc 签名的 App 和全部产物，然后由 `scripts/check_release.py` 用真的工具检查：挂载 DMG 核对签名、版本和 WebRTC.framework 的加载路径；用 `pkgutil --expand-full` 展开 .pkg，核对装到 `/Applications`、不可重定位、没有签名、postinstall 用 `stat -f %Su /dev/console` 改所有者，以及包里的 App 和 DMG 里的是同一个（CDHash 相同）；用 `ditto -x -k` 解开两个更新包，核对里面只有这个 App、版本和构建号对、和 DMG 里的是同一个；解压三个服务端包，用 `file` 检查 Linux 二进制的架构，运行 macOS 二进制的 `--version`，并在临时用户目录下用模拟的 `launchctl` 执行包里的安装、升级和卸载脚本。CI 没有 EdDSA 私钥，不生成 appcast，也不登录 GitHub。真正的 LaunchAgent、Installer 安装、签名公证和 Sparkle 自动更新要在真机上验证。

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
