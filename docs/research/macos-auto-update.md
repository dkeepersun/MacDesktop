# 调研：macOS App 自动更新方案

对应 Linear DKS-141，供「首版的专业感清单」（DKS-137）使用。术语以 [GLOSSARY.md](../../GLOSSARY.md) 和 [docs/ARCHITECTURE.md](../ARCHITECTURE.md) 为准。调研日期 2026-11-26，Sparkle 最新正式版为 2.10.1（2026-10-25，[GitHub Releases](https://github.com/sparkle-project/Sparkle/releases)）。

文中引用的仓库代码在 `main` 分支（如 `server/protocol.go`）。

## 结论

1. **两个 App 都用 Sparkle 2，不自建更新器。** 通过 SPM 接入，更新包用 Developer ID 签名、公证、staple 后用 `ditto` 打 zip，再用 `generate_appcast` 生成带 EdDSA 签名的 appcast。Sparkle 安装时会同时校验 EdDSA 签名，并检查新包是否满足旧包的 designated requirement（DR）。它还处理了隔离属性、原子替换、防降级、LaunchServices 注册、Gatekeeper 预扫描，以及用 launchd 托管安装进程。自建这些的成本和风险都明显更高。
2. **appcast 和安装包托管：推荐放在 Go 服务（EC2）上，走 HTTPS。** 本仓库是私有仓库，私有仓库的 GitHub Releases 资源未登录无法下载，Sparkle 不能直接用。要用 GitHub Releases，得另建一个公开的发布仓库。
3. **主机可以做到无人值守静默更新。** 在 Info.plist 里设 `SUEnableAutomaticChecks=YES` 和 `SUAutomaticallyUpdate=YES`，在委托方法 `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)` 里返回 `true` 接管安装时机，等没有**会话**时再调用 `immediateInstallationBlock` 安装并重启。不要自写无界面的 `SPUUserDriver`，Sparkle 明确不支持这种用法。App 必须装在登录用户可写的位置，否则需要管理员授权，自动更新会停在「只下载」。
4. **TCC 权限可以保留。** 屏幕录制和辅助功能的授权记录的是 DR。只要 bundle id 和 Developer ID Team 不变，新版本满足旧 DR，授权就会保留。但现在开发期用的 Apple Development 签名，DR 和 Developer ID 不同，切换到 Developer ID 后首次需要重新授权一次。
5. **协议现在没有任何版本字段。** 而且 Go 服务和 Swift 两端遇到未知 `type` 或未知断开原因都会断开或抛错。建议首个对外版本之前，先在登记消息里加上协议版本，并把未知枚举值改成宽容解析。

## 1. Sparkle 2 接入

### 1.1 SPM 与基本配置

- 在 Xcode 里用 File › Add Packages… 添加 `https://github.com/sparkle-project/Sparkle`。SPM 接入后，签名和 appcast 工具位于 `../artifacts/sparkle/Sparkle/bin/`（[Sparkle 文档](https://sparkle-project.org/documentation/)）。
- Info.plist 至少要有两个键：`SUFeedURL`（appcast 地址）和 `SUPublicEDKey`（`generate_keys` 输出的 base64 公钥）。私钥存在登录钥匙串里，可以用 `-x` 和 `-f` 导出、导入备份（[Sparkle 文档](https://sparkle-project.org/documentation/)）。
- SwiftUI App 在 `init` 里创建 `SPUStandardUpdaterController`，可以同时传入 updater delegate。初始配置应写在 Info.plist 里，只在用户改设置时才在代码里改 `SPUUpdater` 的属性。不要在启动之后手动调用 `checkForUpdatesInBackground`，否则会干扰 Sparkle 自己的调度（[Programmatic Setup](https://sparkle-project.org/documentation/programmatic-setup/)）。
- 默认每 24 小时在后台检查一次。`SUScheduledCheckInterval` 的下限是 1 小时（[Customization](https://sparkle-project.org/documentation/customization/)）。
- 建议打开的安全选项：`SUVerifyUpdateBeforeExtraction`（解压前先验签，2.7.3 起）和 `SURequireSignedFeed`（appcast 和发行说明也要签名，2.9 起，依赖前者）（[Customization](https://sparkle-project.org/documentation/customization/)）。

### 1.2 EdDSA 签名与 appcast

- 更新包必须做密码学签名。`generate_appcast` 会自动生成签名和 delta 增量包。手动签名用 `sign_update`。启用 `SURequireSignedFeed` 后，appcast 和发行说明文件也要签名（[Publishing](https://sparkle-project.org/documentation/publishing/)）。
- 归档格式支持 `.dmg`、`.zip`、`.tar.*` 和 `.aar`，打包时必须保留符号链接。zip 用 `ditto` 打（[Publishing](https://sparkle-project.org/documentation/publishing/)）。
- `sparkle:version` 对应 `CFBundleVersion`，必须是可比较的构建号，不能用 git 提交哈希。`sparkle:shortVersionString` 对应展示版本（[Publishing](https://sparkle-project.org/documentation/publishing/)）。仓库现在是 `CURRENT_PROJECT_VERSION = 1`、`MARKETING_VERSION = 0.1.0`（`macOS/RemoteDesktop.xcodeproj/project.pbxproj`），发布流水线每次都要递增构建号。Sparkle 安装时会拒绝降级（[`SUPlainInstaller.m`](https://github.com/sparkle-project/Sparkle/blob/2.x/Autoupdate/SUPlainInstaller.m) `performInitialInstallation:`）。
- appcast 里可以用的发布控制：`sparkle:minimumSystemVersion`、`sparkle:criticalUpdate`（不可跳过，可以限定从哪些版本起算）、`sparkle:phasedRolloutInterval`（分 7 组灰度）、`sparkle:channel`，以及 `sparkle:minimumAutoupdateVersion`（低于此版本的不自动升级）（[Publishing](https://sparkle-project.org/documentation/publishing/)）。
- `generate_appcast` 的常用参数：`--download-url-prefix`（下载地址前缀）、`--maximum-deltas`（默认 5）、`--maximum-versions`（默认 3）、`--channel`、`--phased-rollout-interval`、`--critical-update-version`。旧包会移到 `old_updates/`，`--auto-prune-update-files` 会清理两周未动的旧包（[`generate_appcast/main.swift`](https://github.com/sparkle-project/Sparkle/blob/2.x/generate_appcast/main.swift)）。

### 1.3 appcast 托管：Go 服务（EC2）还是 GitHub Releases

Sparkle 本身不限定托管位置，只要求「Serve updates over HTTPS and comply with Apple's App Transport Security requirements」（[Sparkle 文档](https://sparkle-project.org/documentation/)）。主机现在的 Info.plist 只开了 `NSAllowsLocalNetworking`（`macOS/Host/Info.plist`），公网更新地址必须是有效证书的 HTTPS。

| 方案 | 优点 | 问题 |
| --- | --- | --- |
| Go 服务（固定 IP 的 EC2）静态托管 appcast 和 zip | 和信令同一个 HTTPS 入口，ARCHITECTURE 本来就规划了 HTTPS + WebSocket。仓库保持私有。以后可以按**设备**或版本下发不同的 feed（delegate `feedURLStringForUpdater:`，见 [`SPUUpdaterDelegate.h`](https://github.com/sparkle-project/Sparkle/blob/2.x/Sparkle/SPUUpdaterDelegate.h)） | 需要域名和正式 TLS 证书。单实例宕机时无法更新，但只是推迟，不影响已安装版本。旧包和 delta 文件要自己保留和清理 |
| GitHub Releases | 免运维，CDN 分发，URL 稳定（`/releases/latest/download/<asset>`，见 [Linking to releases](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases)） | `dkeepersun/mac_desktop` 是私有仓库（`gh repo view` 显示 `PRIVATE`）。「Private repositories are only accessible to you, people you explicitly share access with」（[About repositories](https://docs.github.com/en/repositories/creating-and-managing-repositories/about-repositories)），Sparkle 匿名下载会失败。必须另建一个公开的发布仓库，同时公开安装包 |
| 混合：appcast 放 Go 服务，zip 放公开的发布仓库 | appcast 很小，可以签名并按设备控制。大文件走 CDN | 两处都要维护。仍然要有公开仓库 |

**推荐 Go 服务托管。** 首版只有一台主机和一两个控制端，带宽不是问题，也不用公开安装包。`generate_appcast --download-url-prefix https://<域名>/updates/host/` 生成后，把 appcast、zip 和 delta 一起上传。主机和控制端分两个 feed，比如 `/updates/host/appcast.xml` 和 `/updates/controller/appcast.xml`。

### 1.4 与 Developer ID、公证的配合

- Sparkle 建议「Notarize and code sign the application via Apple's Developer ID program」。用 Developer ID 签名发布时，Library Validation 不会带来问题。本地调试用 Apple Development 证书运行，或只在 Debug 下关闭 Library Validation（[Sparkle 文档](https://sparkle-project.org/documentation/)）。
- 用 Xcode Archive 导出 Developer ID 版本时，Xcode 会重签 Sparkle 内的 XPC 服务和辅助程序，并保留 Hardened Runtime。只用 Code Sign on Copy 时不会重签框架里的辅助程序，需要手动对 `Sparkle.framework/Versions/B/Autoupdate` 和 `Updater.app` 执行 `codesign -f -s "$CODE_SIGN_IDENTITY" -o runtime`（[Sandboxing](https://sparkle-project.org/documentation/sandboxing/)）。
- 公证要求 Developer ID 证书和 Hardened Runtime（[Notarizing macOS software before distribution](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)）。zip 可以提交公证，但不能 staple。正确顺序是：公证，对 `.app` 执行 `xcrun stapler staple`，再重新用 `ditto -c -k --keepParent` 打 zip（[Customizing the notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)）。这个 zip 就是交给 `generate_appcast` 的更新包。
- EdDSA 密钥和 Developer ID 证书都可以轮换，但同一次更新只能换其中一个（[Sparkle 文档](https://sparkle-project.org/documentation/)）。源码里的规则：用旧公钥验 EdDSA 签名，或新包满足旧包的 DR，二者通过其一即可。不允许删除 EdDSA 公钥，也不允许去掉代码签名（[`SUUpdateValidator.m`](https://github.com/sparkle-project/Sparkle/blob/2.x/Sparkle/SUUpdateValidator.m)）。DR 比对用的是 `SecCodeCopyDesignatedRequirement` 加 `SecStaticCodeCheckValidityWithErrors`（[`SUCodeSigningVerifier.m`](https://github.com/sparkle-project/Sparkle/blob/2.x/Autoupdate/SUCodeSigningVerifier.m)）。
- macOS 13 起，Gatekeeper 会阻止其他团队的程序修改已公证的 App，但「Apps validly signed by the same developer account or team will continue to be able to update each other」（[WWDC22 What's new in privacy](https://developer.apple.com/videos/play/wwdc2022/10096/)）。Sparkle 的 Autoupdate 和 App 同一 Team 签名时，才走原子替换；Team 不一致或 App 自定义了 `NSUpdateSecurityPolicy` 时会退回旧路径（[`SUPlainInstaller.m`](https://github.com/sparkle-project/Sparkle/blob/2.x/Autoupdate/SUPlainInstaller.m)）。所以 Autoupdate 必须和 App 一起用我们的 Developer ID 重签。

### 1.5 关闭 App Sandbox 时的安装方式，以及 Installer/Autoupdate 辅助程序

- 两个 App 都关闭了 App Sandbox（`ENABLE_APP_SANDBOX = NO`，见 `project.pbxproj` 和 ARCHITECTURE）。Sparkle 的沙盒指南对这种情况说「If you do not sandbox your application, you should skip this guide」。Installer、Downloader 两个 XPC 服务只有沙盒 App 才需要，非沙盒 App 可以在构建脚本里删掉以减小体积（[Sandboxing](https://sparkle-project.org/documentation/sandboxing/)）。`SUEnableInstallerLauncherService` 在非沙盒 App 上不要打开（[Customization](https://sparkle-project.org/documentation/customization/)）。
- 安装进程：Sparkle 用 `SMJobSubmit` 把 `Autoupdate` 作为临时 launchd 任务提交，所以 App 退出后安装还能继续。目标位置当前用户可写时提交到用户域，不需要授权；否则用 `AuthorizationCreate` 申请管理员权限，提交到系统域。`Updater.app` 是只能以登录用户身份运行的进度界面（[`SUInstallerLauncher.m`](https://github.com/sparkle-project/Sparkle/blob/2.x/InstallerLauncher/SUInstallerLauncher.m)）。
- 替换过程：新包解除隔离属性，所有者和组改成与旧包一致，优先用 `swapItemAtURL` 原子替换（失败时退回「旧包移到临时目录、新包移入」并支持回滚），在 LaunchServices 注册新包，macOS 14.4 起还会做一次 Gatekeeper 预扫描，避免启动时出现「正在验证…」（[`SUPlainInstaller.m`](https://github.com/sparkle-project/Sparkle/blob/2.x/Autoupdate/SUPlainInstaller.m)）。路径不变，所以 `SMAppService` 登录项仍然指向同一个 App。

## 2. 自建更新与 Sparkle 比较

自建是指自己检查版本、下载、替换。最少要实现的能力就是上面 Sparkle 源码里已经处理的那些：

| 能力 | Sparkle 中的位置 | 自建时的风险 |
| --- | --- | --- |
| 下载内容来源校验（EdDSA）+ 代码签名 DR 校验 + 密钥和证书轮换 | `SUUpdateValidator.m`、`SUCodeSigningVerifier.m` | 只校验 HTTPS 或 Team ID，签名检查可以被绕过。轮换出错会让旧版本永远无法升级 |
| 防降级 | `SUPlainInstaller.m` | 被诱导装回有漏洞的旧版本 |
| 解除隔离属性、保持所有者、原子替换和回滚 | `SUPlainInstaller.m` | 替换一半失败会留下损坏的 bundle。签名失效的已公证 App 在 macOS 13 起会被 Gatekeeper 拦截（[WWDC22](https://developer.apple.com/videos/play/wwdc2022/10096/)） |
| App 退出后仍能继续的安装进程、重启 App | `SUInstallerLauncher.m`（launchd） | 进程不能在自己运行时完成「退出、替换、再启动」，需要额外写一个辅助进程并签名、公证 |
| 需要管理员授权时的处理 | `SUInstallerLauncher.m` | 无人值守场景下卡住且无人知晓 |
| delta、灰度、渠道、强制更新、最低自动升级版本 | `generate_appcast`、appcast 元素 | 都要自己设计格式和工具 |

- **Sparkle 的成本**：多一个依赖（SPM 管理），发布流水线要多加签名、公证、staple、zip、`generate_appcast` 和上传几步。需要保管好 EdDSA 私钥，丢失后只能靠 Developer ID 轮换路径补救。后台 App 的提醒行为需要理解 gentle reminders（见 3.3）。
- **自建的唯一好处**是可以和 Go 服务深度结合，比如由服务推送「有新版本」。但 Sparkle 用 delegate 的 `feedURLStringForUpdater:` 和 `updater(_:shouldProceedWithUpdate:updateCheck:)` 已经可以做按设备的 feed 和拦截（[`SPUUpdaterDelegate.h`](https://github.com/sparkle-project/Sparkle/blob/2.x/Sparkle/SPUUpdaterDelegate.h)），这一点不足以抵消自建的安全风险。

**结论：不自建。**

## 3. 主机：无人值守的静默更新

### 3.1 静默下载与安装

- `SUAutomaticallyUpdate=YES`：默认开启自动下载并安装，更新在后台静默进行。需要授权时可能只下载、不安装（[Customization](https://sparkle-project.org/documentation/customization/)）。
- `SUEnableAutomaticChecks=YES`：默认开启自动检查，并且不再在第二次启动时弹窗询问用户（[Customization](https://sparkle-project.org/documentation/customization/)）。Mac mini 前面没人，这个键必须设置。
- `SUAllowsAutomaticUpdates` 不要设成 `NO`，否则会禁止自动更新（[Customization](https://sparkle-project.org/documentation/customization/)）。
- **不要用自定义 `SPUUserDriver` 去掉界面。** 官方原文：「SPUUserDriver must present a user interface」，它「is not used in a way that eliminates UI or installs updates silently」。静默安装要用 `SUAutomaticallyUpdate`（[Custom User Interfaces](https://sparkle-project.org/documentation/custom-user-interfaces/)）。主机继续用 `SPUStandardUpdaterController` 即可。

### 3.2 等到没有会话时再安装并重启

自动下载后，Sparkle 默认在 App 退出时安装。主机是常驻菜单栏 App，几乎不会退出，所以要接管安装时机（[`SPUUpdaterDelegate.h`](https://github.com/sparkle-project/Sparkle/blob/2.x/Sparkle/SPUUpdaterDelegate.h)）：

- `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)`：更新下载好、准备退出时安装时调用。**返回 `true`** 表示由 App 接管，Sparkle 会暂停当前和后续的更新周期，App 之后调用 `immediateInstallationBlock` 就会安装并重启，不出现任何界面。返回 `false` 则 Sparkle 以后可能弹窗提示（关键更新会立即提示）。两种情况下，App 退出时 Sparkle 都会尝试安装。2.3 起，如果 App 取消了退出，这个 block 可以多次调用。
- `updater(_:shouldPostponeRelaunchForUpdate:untilInvokingBlock:)`：可以推迟重启，作为第二道闸。
- `updaterShouldRelaunchApplication(_:)`：主机要返回 `true`，保证更新后重新上线。
- `updater(_:didDownloadUpdate:)`、`updater(_:willInstallUpdate:)`：可以用来在菜单栏或**管理台**显示「已下载，待空闲安装」。

建议的主机流程：

1. 拿到 `immediateInstallationBlock` 后先保存，进入「待更新」状态。
2. 没有**会话**且持续空闲一段时间（比如 5 分钟）后，先拒绝新的**会话**请求，再调用 block。拒绝原因要么复用现有的 `hostBusy`，要么新增原因，新增时要注意第 5 节的兼容问题。现有断开原因见 `server/protocol.go` 的 `disconnectReason`。
3. 如果检查和重启之间有**会话**请求进来，因为第 2 步已经先拒绝，不会被打断。
4. 主机本身退出（重启、注销）时，Sparkle 也会在退出时安装，这是兜底。

### 3.3 不弹窗：后台 App 的 gentle reminders

- 主机是 `LSUIElement` App（`INFOPLIST_KEY_LSUIElement = YES`）。没有实现 `supportsGentleScheduledUpdateReminders` 的无 Dock App 会收到调度相关的日志警告。2.2 起，定时提醒不会抢走其他 App 的焦点，但 App 长时间没有退出或安装需要授权时，仍然可能弹窗（[Gentle Reminders](https://sparkle-project.org/documentation/gentle-reminders/)）。
- 主机应实现 `SPUStandardUserDriverDelegate` 的 `supportsGentleScheduledUpdateReminders`，并在 `standardUserDriverShouldHandleShowingScheduledUpdate(_:andInImmediateFocus:)` 里返回 `false`，自己在菜单栏显示状态。配合 3.2 的接管，Sparkle 不会主动弹窗。

### 3.4 避免卡在「需要授权」

- 安装位置不可写时需要管理员授权，自动更新会退化为只下载（见 3.1），无人值守场景会一直卡住。官方建议测试授权路径时用 `sudo chown root` 模拟（[Custom User Interfaces](https://sparkle-project.org/documentation/custom-user-interfaces/)）。
- 部署要求：主机由 Mac mini 上登录的那个用户拖进 `/Applications`（或 `~/Applications`），这样 bundle 归该用户所有。首版的验收清单里要加一项：`sudo chown root` 后确认菜单栏能提示「需要机主授权更新」。

### 3.5 更新后屏幕录制、辅助功能权限是否保持

- Apple TN3127 用的就是「软件更新从 1.2 换成 1.3」的例子：macOS 在隐私授权数据库里记录 App 的 DR，每次访问受保护资源时检查当前版本是否满足当初记录的 DR（[TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)）。
- Xcode 生成的 Developer ID DR 由 `anchor apple generic`、`identifier "<bundle id>"` 和「Developer ID Application 证书且 `leaf[subject.OU]` 等于 Team ID」组成（[TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)）。DR 只约束证书类型和 Team ID，不绑定某一张证书，所以续签的 Developer ID 证书也满足（这是根据 DR 内容做的推论，TN3127 没有直接这么写）。**只要 bundle id（`com.dkeepersun.macdesktop.host`）和 Team ID 不变，Sparkle 更新后两项授权都会保留。** Sparkle 自己也检查新包满足旧 DR（1.4 节），两个条件一致。
- 会失效的情况：
  - **Apple Development 切换到 Developer ID**：Apple Development 的 DR 要求 `leaf[subject.CN] = "Apple Development: …"`，「This Apple Development DR is very different from the DR used by Developer ID」，切换后系统会重新询问（[TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)）。项目现在用 Personal Team 的 Apple Development 签名（`CODE_SIGN_IDENTITY = "Apple Development"`，ARCHITECTURE「代码组织」），所以首次切到 Developer ID 时机主要在 Mac mini 上重新授权一次。之后的 Developer ID 更新不再需要。
  - Ad hoc 签名的 DR 绑定到具体版本，每次构建都会重新询问（[TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)）。
  - 修改 bundle id，或改用另一个 Team 签名。
- 发布检查建议：每次发布前对新旧两个 `.app` 运行 `codesign --display -r -`，确认 DR 一致（命令见 TN3127）。
- 与更新无关、但同样影响无人值守的问题：macOS 15 对屏幕录制有定期的再确认提示，Apple DTS 在[开发者论坛](https://developer.apple.com/forums/thread/756908)里提到过无头 Mac mini 受影响。这不是更新导致的，建议单独开票调研。

## 4. 控制端

- 控制端有人操作，用 `SPUStandardUpdaterController` 的标准界面，加一个「检查更新…」菜单项（[Programmatic Setup](https://sparkle-project.org/documentation/programmatic-setup/)）。
- 允许自动下载，在退出时安装。**会话**进行中不要打断：可以在 `updater(_:shouldPostponeRelaunchForUpdate:untilInvokingBlock:)` 里推迟到**会话**结束（[`SPUUpdaterDelegate.h`](https://github.com/sparkle-project/Sparkle/blob/2.x/Sparkle/SPUUpdaterDelegate.h)）。
- 控制端的辅助功能权限同样按 3.5 的 DR 规则保留。

## 5. 主机与控制端版本不一致时的协议兼容

### 5.1 现状：没有版本字段，解析很严格

- `protocol/signaling/*.json`、`protocol/input/*.json` 和 `server/protocol.go` 里都**没有任何版本字段**。登记消息只有 `type`、`name`、`installationId` 和可选的 `authorization`（`protocol/signaling/register-host.json`，`server/protocol.go` 的 `registration`）。
- 三方遇到不认识的内容时的行为：

| 位置 | 未知 `type` | 未知断开原因 `reason` | 多出来的字段 |
| --- | --- | --- | --- |
| Go 服务 | `decodeMessage` 返回错误，`handle` 拿到 `nil` 后返回 false，用 `StatusPolicyViolation` 关闭 WebSocket（`server/protocol.go`，`server/signaling.go`） | `disconnectReason.UnmarshalJSON` 报错，结果同上。服务还按角色校验 `sessionEnded` 的原因（`server/signaling.go` `handle`） | 忽略。`encoding/json` 默认忽略没有对应字段的键（[encoding/json](https://pkg.go.dev/encoding/json#Unmarshal)） |
| 主机和控制端的信令（Swift） | `SignalingMessage.Kind` 解码失败并抛错，`SignalingSocket.run` 退出，连接被关闭（`macOS/RemoteDesktopKit/Sources/RemoteCore/SignalingSocket.swift`） | `DisconnectReason` 是 `String` 原始值枚举，解码失败，结果同上（`SignalingMessage.swift`） | 忽略。自定义 `init(from:)` 只读取已知的键 |
| 数据通道上的键鼠消息（Swift） | `try? JSONDecoder().decode(InputMessage.self, …)` 失败后交给光标接收器，都不认识就丢弃（`macOS/RemoteDesktopKit/Sources/RemoteCore/SessionPeer.swift`） | 不适用 | 忽略 |

- 也就是说，**加可选字段是兼容的；加新消息类型或新枚举值（比如新的断开原因 `hostUpdating`）对旧版本是破坏性的**。表现是被断开连接，而不是功能降级。

### 5.2 问题清单

1. 三方各自升级：Go 服务、主机和控制端。Go 服务不只转发，还校验消息类型和断开原因，所以每次协议变化都要**先升级服务**。
2. 主机无人值守更新后可能比控制端新（反过来也一样）。新主机发出的新原因或新消息会让旧控制端的信令连接直接断开，用户只会看到「已断开」。
3. 数据通道上，新的键鼠语义消息会被旧主机**静默丢弃**。如果是「全部松开」这类安全相关的消息，后果是卡键，而不是报错。
4. 没有版本信息，就无法在界面上提示「请更新主机」或「请更新控制端」，也无法在服务端拒绝过旧的版本。
5. 先有鸡还是先有蛋：版本协商字段必须在第一个对外版本里就有，之后再加，旧版本既不会发送也不会理解。

### 5.3 常见做法（只列，不做设计）

- **在登记消息里带协议版本或能力列表**，比如 `protocolVersion: 1` 或 `capabilities: [...]`。服务在 `deviceList` 和 `sessionStarted` 里带上对端的版本，让两端知道对方支持什么，按能力降级。
- **宽容读取**：忽略未知字段（现在已经是这样）。未知枚举值映射到 `unknown` 并按通用断开处理。未知消息类型记日志后忽略，而不是断开（登记阶段仍然严格）。
- **只做增量变更**：同一个主版本内只加可选字段或可忽略的消息。破坏性变更才升主版本，服务以明确的原因拒绝不兼容的登记，客户端显示「请更新」。
- **规定升级顺序和兼容窗口**：服务先升，然后主机，最后控制端。保证 N 与 N−1 互通。
- **WebSocket 子协议协商**：用 `Sec-WebSocket-Protocol` 做粗粒度的版本选择（[RFC 6455 §1.9](https://www.rfc-editor.org/rfc/rfc6455#section-1.9)）。
- **用更新渠道配合强制升级**：用 Sparkle 的 `sparkle:criticalUpdate` 和 `sparkle:minimumAutoupdateVersion` 尽快拉齐版本（[Publishing](https://sparkle-project.org/documentation/publishing/)）。
- **契约测试**：`protocol/` 的样例已经同时被 Go（`server/protocol_test.go` 的 `TestSignalingFixturesRoundTrip`）和 Swift（`macOS/RemoteDesktopKit/Tests/RemoteCoreTests/SignalingMessageTests.swift`）读取。可以保留旧版本的样例目录作为回归测试，验证新代码仍然能解析旧消息。

## 6. 给「首版专业感清单」的建议条目

1. 加入付费 Apple Developer Program，由 Account Holder 生成 Developer ID Application 证书（「you must be the Account Holder of your development team in the Apple Developer Program」，见 [Developer ID](https://developer.apple.com/developer-id/)）。Personal Team 不是 Developer Program 成员，拿不到这个证书。发布构建改用 Developer ID 签名，开启 Hardened Runtime，公证并 staple。
2. 两个 App 用 SPM 接入 Sparkle 2，删掉不需要的 XPC 服务。Info.plist 配置 `SUFeedURL`、`SUPublicEDKey`、`SUVerifyUpdateBeforeExtraction`、`SURequireSignedFeed`。主机额外配置 `SUEnableAutomaticChecks` 和 `SUAutomaticallyUpdate`。
3. Go 服务以 HTTPS 提供 `/updates/host/` 和 `/updates/controller/` 两个 feed。写一个发布脚本，串起签名、公证、staple、`ditto`、`generate_appcast` 和上传。EdDSA 私钥离线备份。
4. 主机实现「空闲时安装」：接管 `willInstallUpdateOnQuit`，在没有**会话**时安装，安装前先拒绝新的**会话**，菜单栏显示更新状态，实现 gentle reminders。
5. 验收：在 Mac mini 上从 Developer ID 版本 N 自动更新到 N+1，确认屏幕录制和辅助功能权限仍然有效，登录项仍然有效，主机自动重新上线。再用 `sudo chown root` 验证需要授权时的提示。
6. 首个对外版本之前，在登记消息里加上协议版本，并把 Swift 和 Go 对未知断开原因、未知消息类型的处理改成宽容解析（需要另开设计票）。
