# 对外分发 macOS App：签名、公证与打包

调研工单：DKS-140。调研日期：2026-11-26。基于 `origin/main` 的 `3b3a121`，本机 Xcode 27.2。

## 结论

- **必须加入付费的 Apple Developer Program。** Personal Team 不是开发者计划会员，拿不到 Developer ID 证书，也就无法公证。Developer ID Application 证书只能由 Account Holder 或 Admin 创建。
- **分发链路固定为四步：** 用 Developer ID Application 签名，开启 Hardened Runtime，带安全时间戳，去掉 `get-task-allow`；然后 `notarytool submit --wait`，再 `stapler staple`。从 macOS 15 起，未公证的 App 不能再用 Control-点按绕过 Gatekeeper，用户只能去「系统设置 > 隐私与安全性」手动放行。所以首版对外分发必须公证。
- **WebRTC.framework 不需要 `disable-library-validation`。** 库验证只要求被加载的框架由 Apple 签名，或者和主可执行文件的 Team ID 相同。stasel/WebRTC 的原始二进制只有 ad hoc 签名，Xcode 嵌入时会用我们自己的身份重签，Team ID 与 App 一致，可以通过库验证。WebRTC 也不需要 JIT 之类的 runtime exception。两个 App 都不需要额外的 entitlement 文件。
- **关闭 App Sandbox 不影响 Developer ID 分发。** 公证的要求里没有 App Sandbox，它只是 Mac App Store 的硬性要求。屏幕录制、辅助功能（`CGEventTap`、`CGEvent.post`）和 `SMAppService` 都由 TCC 和登录项机制管理，不随 Sandbox 开关而变。关闭 Sandbox 反而避开了「沙盒 App 不能使用辅助功能权限」这个限制。
- **从 Personal Team 换成 Developer ID 后，已授予的 TCC 权限会失效。** 系统按签名里的指定要求（designated requirement，DR）识别 App。Apple Development 签名的 DR 绑定开发证书的 Common Name，Developer ID 签名的 DR 绑定 Developer ID 的证书 OID 和 Team ID，两者互不满足。所以机主要为**主机**重新授予屏幕录制和辅助功能，为**控制端**重新授予辅助功能。之后的 Developer ID 版本之间 DR 不变，升级时权限可以保留。
- **打包：两个 App 分别出一个 DMG。** **主机**和**控制端**装在不同的 Mac 上，各自只有一个 App 包，不需要安装脚本，也不需要往固定位置写文件。登录后启动用 App 自己调用的 `SMAppService.mainApp`，不需要 pkg。每个 DMG 用 Developer ID Application 签名，只公证、staple 最外层的 DMG。
- **DKS-135 是前置条件。** 公证只检查签名和恶意内容，不检查 `@rpath` 能否解析。缺少 `@executable_path/../Frameworks` 的 App 照样能公证通过，到用户机器上照样在启动时崩溃。所以发布流程里也要保留 DKS-135 加在 `scripts/verify.sh` 里的产物检查，最好再加一次在干净机器上的启动冒烟测试。

## 本工程需要改的地方

1. **账号与证书（人工）**：加入 Apple Developer Program，生成 Developer ID Application 证书（只有 Account Holder 或 Admin 能做）。新团队的 Team ID 是否还是 `Z55NXGS5PM`，以开发者账号里显示的为准。另外创建一个 App Store Connect API 密钥，给 `notarytool` 和 CI 用。
2. **`macOS/RemoteDesktop.xcodeproj/project.pbxproj`**：
   - 在 Release 配置里设 `ENABLE_HARDENED_RUNTIME = YES`。当前 `-showBuildSettings` 的结果是 `ENABLE_HARDENED_RUNTIME = NO`。Debug 也可以一起开，提前暴露 Hardened Runtime 带来的问题。
   - 签名身份：保留项目级的 `CODE_SIGN_IDENTITY = "Apple Development"` 和 Automatic 签名，用于日常构建。分发签名放到 `xcodebuild -exportArchive` 阶段，用 `ExportOptions.plist` 的 `method = developer-id` 完成，不要把 Release 配置改成 Developer ID，否则本地 Release 构建和 `scripts/verify.sh --signed` 都会依赖分发证书。
   - DKS-135（PR #25）里加的 `LD_RUNPATH_SEARCH_PATHS = $(inherited) @executable_path/../Frameworks` 要先合入。`origin/main` 上的两个 App target 都还没有这项设置。
   - 不需要新增 `.entitlements` 文件，也不要加 `com.apple.security.cs.disable-library-validation`。`CODE_SIGN_INJECT_BASE_ENTITLEMENTS = YES` 可以保持不变，因为 Xcode 导出时会自动去掉 `get-task-allow`。
3. **新增 `macOS/ExportOptions.plist`**：`method = developer-id`，`signingStyle = manual`，`signingCertificate = Developer ID Application`，`teamID = <新 Team ID>`。两个 scheme 可以共用这一份。
4. **新增发布脚本，例如 `scripts/release.sh`**：不要放进 `scripts/verify.sh`，因为后者也在 Codex 沙盒里跑，而沙盒里签名会卡住（见 `docs/agents/symphony.md`）。对每个 scheme 依次执行：
   1. `xcodebuild archive`，然后 `xcodebuild -exportArchive -exportOptionsPlist macOS/ExportOptions.plist`；
   2. `codesign --verify --deep --strict -vvv`，用 `codesign -dvv` 确认有 `Timestamp=` 和 `flags=0x10000(runtime)`；复用 DKS-135 的 `WebRTC.framework` 和 `LC_RPATH` 检查；
   3. 用 `hdiutil create` 生成 UDZO 格式的 DMG，并用 `codesign -s "Developer ID Application" --timestamp -i <标识> <dmg>` 签名；
   4. 用 `xcrun notarytool submit <dmg> --key … --key-id … --issuer … --wait` 提交公证，失败时用 `notarytool log` 拉取日志；
   5. `xcrun stapler staple <dmg>`，然后用 `spctl -vvv --assess --type exec <App>` 确认能通过。
5. **新增 `.github/workflows/release.yml`**：只在推送 tag 或手动 `workflow_dispatch` 时触发，不在 `pull_request` 上运行。沿用 `verify.yml` 的 self-hosted Mac mini runner。证书和 API 密钥放进仓库 secrets，在临时 keychain 中导入，任务结束时无论成功与否都删除这个 keychain。详见「在 GitHub Actions 上自动化」。
6. **`scripts/verify.sh`**：不改签名流程。可以选择加一项不需要签名的检查：读取 Release 的 build settings，确认 `ENABLE_HARDENED_RUNTIME = YES`，防止有人误关。
7. **App 代码（后续 spec 再定）**：
   - **主机**调用 `SMAppService.mainApp.register()` 前，先检查自己是否在 `/Applications` 下运行。如果用户直接在 DMG 里打开 App，系统会做路径随机化（App Translocation）。
   - **主机**的权限面板要能处理 `SMAppService.Status.requiresApproval`，并提供按钮调用 `openSystemSettingsLoginItems()`。
8. **文档**：`docs/ARCHITECTURE.md` 第 40 行和第 105 行改为指向本文。首版专业感清单里要写明「换成 Developer ID 签名后需要重新授权一次」。

---

## 1. Developer ID 证书、公证和 stapling

### 1.1 需要的账号和证书

- 没有加入开发者计划的账号，在 Xcode 里显示为 Personal Team（[Choosing a Membership](https://developer.apple.com/support/compare-memberships/)）。
- 要生成 Developer ID 证书，必须是 Apple Developer Program 中开发团队的 Account Holder（[Signing Mac Software with Developer ID](https://developer.apple.com/developer-id/)）。证书类型说明里写明，只有 Account Holder 或 Admin 能创建分发证书，以个人身份加入时你就是 Account Holder（[Certificate types](https://developer.apple.com/help/account/reference/certificate-types/)）。
- Developer ID Application 证书用于「在 Mac App Store 之外分发前签名 Mac App」。Developer ID Installer 证书用于签名 pkg 安装包（[Certificate types](https://developer.apple.com/help/account/reference/certificate-types/)）。
- 证书过期后，用户仍然可以下载、安装和运行过期前签名的版本，但新版本必须用新证书签名（[Certificate types](https://developer.apple.com/help/account/reference/certificate-types/)）。

### 1.2 公证前必须满足的条件

Apple 公证服务要求（[Notarizing macOS software before distribution](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)）：

- 所有可执行文件都有有效签名；
- 使用 Developer ID 证书签名，不能用 Apple Development、ad hoc 或本地开发证书；
- App 和命令行 target 开启 Hardened Runtime；
- 签名带安全时间戳；
- 不带值为 `true` 的 `com.apple.security.get-task-allow`；
- 链接 macOS 10.9 或更新的 SDK；
- entitlements 是格式正确的 XML。

列表里没有 App Sandbox。此外，从 macOS 10.15 起，所有用 Developer ID 分发、在 2019 年 6 月 1 日之后构建的软件都必须公证（同一页面）。

**Xcode 的默认行为：**

- 普通 build 不加安全时间戳，只有 archive 和导出时才加（[Resolving common notarization issues](https://developer.apple.com/documentation/security/resolving-common-notarization-issues)）。
- `CODE_SIGN_INJECT_BASE_ENTITLEMENTS = YES` 会让 Xcode 在 build 时注入 `get-task-allow`。走标准导出流程时，Xcode 会自动去掉这个 entitlement（同一页面）。

**macOS 15 的变化：** 用户不能再用 Control-点按来打开签名不正确或未公证的软件，必须去「系统设置 > 隐私与安全性」放行（[Updates to runtime protection in macOS Sequoia](https://developer.apple.com/news/?id=saqachfa)）。本工程最低支持 macOS 15，所以不公证的 DMG 对普通用户来说几乎不可用。

### 1.3 用命令行完成公证

以下内容来自 [Customizing the notarization workflow](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)，除非另行注明：

- **导出 App：** 先 `xcodebuild archive`，再 `xcodebuild -exportArchive -exportOptionsPlist …`。`-exportOptionsPlist` 支持的键可以用 `xcodebuild -help` 查看。本机 Xcode 27.2 的帮助中，`method` 的可选值包括 `developer-id`，`signingCertificate` 的自动选择器包括 `"Developer ID Application"`（本机 `xcodebuild -help` 输出）。
- **提交格式：** `.app` 不能直接提交，要先用 `ditto -c -k --keepParent` 打成 zip。也可以直接提交 UDIF 磁盘映像或已签名的 flat pkg。公证服务会处理嵌套的容器，并为每一层生成票据。
- **提交：** `xcrun notarytool submit <文件> --wait`。凭据有三种传法：
  - `--keychain-profile`，配合 `store-credentials` 事先存入 keychain；
  - `--apple-id`、`--team-id` 加 App 专用密码；
  - App Store Connect API 密钥：`--key`、`--key-id`、`--issuer`（本机 `xcrun notarytool submit --help` 输出）。

  在 CI 里适合用 API 密钥，因为它不依赖某个人的 Apple ID 和双重认证。
- **查看日志：** `xcrun notarytool log <id> …`。即使公证成功也要看日志，里面可能有警告。
- **Stapling：** `xcrun stapler staple` 可以作用于 App、bundle、磁盘映像和 flat pkg，但不能作用于 zip。不 staple 时，Gatekeeper 会在线查找票据，Mac 离线时可能拦截安装或运行（[Packaging Mac software for distribution](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)）。
- **限制：** 构建机需要能访问公证服务使用的 S3 端点，以及 `stapler` 使用的 CloudKit 地址段。大多数提交 5 分钟内完成。每天最多公证 75 次。
- **嵌套容器只公证最外层。** 但每一层能签名的容器都要签名（[Packaging Mac software for distribution](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)）。
- **出错时自检：** `codesign -vvv --deep --strict` 检查签名，`spctl -vvv --assess --type exec` 检查当前系统策略是否放行（[Resolving common notarization issues](https://developer.apple.com/documentation/security/resolving-common-notarization-issues)）。

### 1.4 在 GitHub Actions 上自动化

- **导入证书：** GitHub 官方的做法是把 `.p12` 证书 Base64 编码后存进 secrets，在 `$RUNNER_TEMP` 下创建临时 keychain，依次执行：
  - `security create-keychain`；
  - `security import … -A -t cert -f pkcs12`；
  - `security set-key-partition-list -S apple-tool:,apple:`。

  self-hosted runner 不会在任务后销毁，所以最后一步要始终执行 `security delete-keychain`（[Installing an Apple certificate on macOS runners for Xcode development](https://docs.github.com/en/actions/how-tos/deploy/deploy-to-third-party-platforms/sign-xcode-applications)）。本工程用的正是 self-hosted Mac mini runner（`.github/workflows/verify.yml`），所以这一步不能省。
- **Developer ID 签名不需要 provisioning profile。** 只有用到受限 entitlement 时才需要（[TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)：「A Mac app that uses no restricted entitlements doesn't need a provisioning profile」）。本工程目前没有用到受限 entitlement，见 3.4 节。
- **公证凭据：** 用 App Store Connect API 密钥，把 `.p8` 文件、Key ID 和 Issuer ID 存进 secrets。`xcodebuild` 也可以通过 `-authenticationKeyPath`、`-authenticationKeyID`、`-authenticationKeyIssuerID` 配合 `-allowProvisioningUpdates` 使用同一个密钥（本机 `xcodebuild -help` 输出）。如果用手动签名、自己导入 `.p12`，就不需要后面这组参数。
- **触发方式：** release workflow 只在 tag 或 `workflow_dispatch` 时触发，避免 `pull_request` 任务接触到签名 secrets。这是本文的建议，不是 GitHub 的强制要求。

## 2. Hardened Runtime 与内嵌的 WebRTC.framework

- Hardened Runtime 默认开启库验证：除非框架、插件或库由 Apple 签名，或者与主可执行文件的 Team ID 相同，否则不允许加载。只有加载其他第三方开发者签名的插件时，才需要 `com.apple.security.cs.disable-library-validation`。关闭库验证后，Gatekeeper 会做额外检查（[Disable Library Validation Entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.cs.disable-library-validation)）。不托管插件的可执行文件不要关闭库验证（[Resolving common notarization issues](https://developer.apple.com/documentation/security/resolving-common-notarization-issues)）。
- 共享库和框架继承宿主可执行文件的 entitlements，entitlements 只加给可执行文件（[Hardened Runtime](https://developer.apple.com/documentation/security/hardened-runtime)）。框架也不需要 `-o runtime`，这个选项只用于主可执行文件（[Creating distribution-signed code for macOS](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac)）。
- **stasel/WebRTC 的实际情况（本机检查）：**
  - `WebRTC.xcframework` 本身没有签名（`codesign -dvv` 输出「code object is not signed at all」）。
  - 其中 `macos-x86_64_arm64/WebRTC.framework` 的二进制是 `flags=0x20002(adhoc,linker-signed)`，`TeamIdentifier=not set`。
  - 本机 `/Applications/Host.app` 由 Xcode 用 Personal Team 签名，包内 `Contents/Frameworks/WebRTC.framework` 的签名是 `Authority=Apple Development: …`、`TeamIdentifier=Z55NXGS5PM`，说明 Xcode 嵌入时用 App 的身份重签了这个框架。

  换成 Developer ID 导出后，框架会由同一 Team 重签，满足库验证，不需要 `disable-library-validation`。如果哪天绕过 Xcode、自己拷贝框架，就必须先用 `codesign -s "Developer ID Application" -f --timestamp` 签框架，再签 App，顺序是从内到外，并且不要用 `--deep` 签名（[Creating distribution-signed code for macOS](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac)）。
- stasel/WebRTC 以动态 XCFramework 发布，README 声明不修改源码和二进制。README 没有提到签名或公证（[stasel/WebRTC](https://github.com/stasel/WebRTC)）。Xcode 会记住 XCFramework 的签名身份，签名被移除或签名者变化时，构建会报错（[Verifying the origin of your XCFrameworks](https://developer.apple.com/documentation/xcode/verifying-the-origin-of-your-xcframeworks)）。stasel 的 XCFramework 本来就没有签名，所以这项检查对它不起作用，版本只能靠 `Package.resolved` 锁定的 revision 保证。
- **其他 runtime exception：** 可选的有 JIT、未签名可执行内存、DYLD 环境变量、关闭库验证、关闭可执行内存保护、调试器（[Configuring the hardened runtime](https://developer.apple.com/documentation/xcode/configuring-the-hardened-runtime)）。本工程不需要这些，但这一点要靠实测确认，见「待实测」。
- **资源访问 entitlement：** 本工程不用麦克风或摄像头。`macOS/RemoteDesktopKit/Sources` 里没有音频轨道，也没有麦克风相关的代码。所以不需要 `com.apple.security.device.audio-input` 或 camera。以后如果加入远程音频，就要加 Audio Input entitlement 和用途说明。
- **加入 Hardened Runtime 后，DYLD 环境变量不再生效**（[Hardened Runtime](https://developer.apple.com/documentation/security/hardened-runtime)，Allow DYLD environment variables）。所以 DKS-135 那类问题不能靠 `DYLD_FRAMEWORK_PATH` 临时绕过，只能修 `LC_RPATH`。

## 3. 关闭 App Sandbox 的影响

### 3.1 对 Developer ID 分发

- 只有通过 Mac App Store 分发才必须启用 App Sandbox（[App Sandbox](https://developer.apple.com/documentation/security/app-sandbox)）。
- 公证的要求里没有 Sandbox（[Notarizing macOS software before distribution](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)）。
- 所以 `ENABLE_APP_SANDBOX = NO` 不妨碍 Developer ID 加公证的分发。

### 3.2 对屏幕录制、辅助功能和 `CGEventTap`

- 关闭 Sandbox 不等于不需要授权。这些权限都由 TCC 管理，与 Sandbox 无关。
  - **主机**用 `CGPreflightScreenCaptureAccess` 和 `CGRequestScreenCaptureAccess` 处理屏幕录制（`macOS/RemoteDesktopKit/Sources/HostCore/HostPermissions.swift`），用 `AXIsProcessTrustedWithOptions` 和 `CGRequestPostEventAccess` 处理辅助功能和事件注入（`HostPermissions.swift`、`PostedMouseEvent.swift`）。
  - **控制端**用 `.defaultTap` 方式的 `CGEvent.tapCreate` 截获键盘（`macOS/RemoteDesktopKit/Sources/ControllerCore/KeyboardEventTap.swift`）。
- Apple 文档写明，event tap 只有在进程以 root 运行或「辅助设备访问」已开启时，才能收到按键事件（[CGEvent.tapCreate](https://developer.apple.com/documentation/coregraphics/cgevent/tapcreate(tap:place:options:eventsofinterest:callback:userinfo:))）。
- 如果改成沙盒 App：Apple DTS 表示，沙盒 App 可以用输入监控权限（`CGEventTap`），但不能使用辅助功能权限（除非借助临时例外 entitlement），DTS 也不支持在沙盒 App 里使用通用辅助功能 API（[Apple Developer Forums 780626，DTS 回复](https://developer.apple.com/forums/thread/780626)）。本工程的**主机**依赖辅助功能来注入键鼠，所以保持关闭 Sandbox 是对的。这也意味着本工程走不了 Mac App Store。

### 3.3 对 `SMAppService` 登录后启动

- 从 macOS 13 起，用 `SMAppService` 注册登录项、LaunchAgent 和 LaunchDaemon（[SMAppService](https://developer.apple.com/documentation/servicemanagement/smappservice)）。对 `mainApp` 调用 `register()` 后，App 会在之后每次登录时启动。如果用户没有批准，`register()` 返回 `kSMErrorLaunchDeniedByUser`（[register()](https://developer.apple.com/documentation/servicemanagement/smappservice/register())）。
- 如果用户在系统设置里撤销了同意，状态会是 `requiresApproval`（[SMAppService.Status.requiresApproval](https://developer.apple.com/documentation/servicemanagement/smappservice/status-swift.enum/requiresapproval)）。用户可以在「系统设置 > 通用 > 登录项」里看到是哪个 App 提供了这些项（[Updating your app package installer to use the new Service Management API](https://developer.apple.com/documentation/servicemanagement/updating-your-app-package-installer-to-use-the-new-service-management-api)）。
- Apple 文档没有说这套机制与 Sandbox 有关。`mainApp` 方式也不需要 pkg 或 helper，所以对本工程没有额外的打包要求。
- 需要注意：如果用户直接在 DMG 或下载目录里打开 App，Gatekeeper 在第一次启动时会做路径随机化（[Packaging Mac software for distribution](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)，「Test your distributed product」）。所以**主机**最好在移到 `/Applications` 之后再注册登录项。`SMAppService` 在路径随机化下的具体表现，Apple 文档没有说明，需要实测。

### 3.4 macOS 15 上的屏幕录制提醒（可选项）

- Apple 为 VNC 类 App 提供 `com.apple.developer.persistent-content-capture` entitlement，让 App 能持续访问屏幕采集。这个 entitlement 要先提交申请表，获批后才能加到 App 的 profile 里（[Persistent Content Capture Entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.persistent-content-capture)）。
- 它属于受限 entitlement，一旦使用，就要在 App 里嵌入 Developer ID provisioning profile（`Contents/embedded.provisionprofile`）（[TN3125](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)）。
- macOS 15.1 的发布说明提到，可以用 MDM 键 `forceBypassScreenCaptureAlert` 关闭内容采集提醒（[macOS 15.1 Release Notes](https://developer.apple.com/documentation/macos-release-notes/macos-15_1-release-notes)）。
- 这一项不阻塞首版分发。是否申请，要等无人值守场景下实测到周期性提醒之后再决定。

## 4. 从 Personal Team 换成 Developer ID 后的 TCC 权限

- macOS 把 App 的 DR 记录在隐私授权数据库里，每次访问受保护资源时，检查当前版本是否仍满足原来的 DR（[TN3127: Inside Code Signing: Requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)，「Designated requirement」）。
- **Apple Development 签名的 DR** 要求叶证书的 CN 为 `Apple Development: …`，签发者带 OID `1.2.840.113635.100.6.2.1`。**Developer ID 签名的 DR** 要求签发者带 OID `1.2.840.113635.100.6.2.6`、叶证书带 `1.2.840.113635.100.6.1.13`，并且叶证书的 OU 等于 Team ID。TN3127 明确写道，先用 Apple Development 版本获得麦克风权限，再运行 Developer ID 版本，系统会再次弹出授权提示（同一 technote，「Xcode designated requirement for Apple Development code」）。
- **本机实测**：`/Applications/Host.app` 的 DR 为

  ```
  identifier "com.dkeepersun.macdesktop.host" and anchor apple generic and certificate leaf[subject.CN] = "Apple Development: …" and certificate 1[field.1.2.840.113635.100.6.2.1] /* exists */
  ```

  这里隐去了个人姓名。这与 TN3127 描述的一致，Developer ID 版本不会满足这个 DR。
- **结论**：
  - **主机**的屏幕录制、辅助功能（含事件注入），以及**控制端**的辅助功能，在第一次运行 Developer ID 版本时都要重新授予。
  - 不需要卸载旧版。开发机上，可以用 `tccutil reset <服务> <bundle id>` 清掉旧记录，例如 `tccutil reset ScreenCapture com.dkeepersun.macdesktop.host`，让系统重新提示（`man tccutil`）。
  - 之后各个 Developer ID 版本只要 bundle identifier 和 Team ID 不变，就满足同一个 DR，升级时会保留授权（TN3127：默认 DR 保证「a privilege … acquired by an existing version of your app is still available to a new version」）。
  - 首版对外分发时，要么直接用 Developer ID 版本给机主做首次授权，要么在版本说明里写明需要重新授权一次。
- **Team ID 也可能变化。** 如果加入开发者计划后 Team ID 变了，开发期的 Apple Development 签名同样会换 DR，开发机上也要重新授权。

## 5. 打包形式

- **zip** 本身不能签名，也不能 staple。**DMG** 可以签名，适合只有一个 App 包的产品，用户可以拖到「应用程序」里。**pkg** 必须用 Developer ID Installer 签名，适合有多个组件、需要装到固定位置或安装时要跑脚本的产品（[Packaging Mac software for distribution](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)）。
- **DMG 的做法**：用 `hdiutil create` 生成，用 Developer ID Application 身份执行 `codesign -s … --timestamp -i <标识>`。如果用第三方工具美化 DMG，产物必须是 Developer ID Application 签名的 UDZO 格式（同一页面）。
- **本工程的选择：两个 DMG**，例如 `Host-0.1.0.dmg` 和 `Controller-0.1.0.dmg`。理由：
  - **主机**和**控制端**装在不同的 Mac 上（`GLOSSARY.md`），合成一个安装包会让每台机器都装上用不到的 App；
  - 每个产品都只有一个 App 包，没有 daemon，也不需要写到固定位置；
  - 登录后启动由**主机**自己调用 `SMAppService.mainApp`，不需要 pkg 的安装脚本。
- **测试**：Apple 建议在另一台 Mac 上测试几种情况：全新安装、覆盖升级、同版本装在不同位置、换一个用户账号运行，以及不移动 App 直接从 DMG 打开时的路径随机化（同一页面，「Test your distributed product」）。这正好覆盖 DKS-135 人工验收里「在另一台 Mac 上打开」那一项。

## 6. 与 DKS-135 的关系

- DKS-135（状态 Human Review，PR #25）修的是两个 App 缺少 `LC_RPATH @executable_path/../Frameworks`，导致 dyld 找不到内嵌的 WebRTC.framework。修法是在两个 App target 的 Debug 和 Release 上都设置 `LD_RUNPATH_SEARCH_PATHS`，并在 `scripts/verify.sh` 里检查产物。本调研不改这部分。
- 两者的关系：
  - 公证要求签名有效、启用 Hardened Runtime，但不检查动态库能否解析。缺 rpath 的 App 同样能公证、staple 成功，到用户机器上同样会崩溃。所以 DKS-135 的修复必须先合入，release 脚本也要对导出后的 App 再做一次同样的检查。
  - Hardened Runtime 的库验证只看签名的 Team ID，不影响 `@rpath` 解析。DKS-135 修好后，开启 Hardened Runtime 不会带来新的加载问题，前提是 WebRTC 由同一 Team 重签（见第 2 节）。
  - 本机 `/Applications/Host.app`（带 DKS-135 的修复）当前是 `flags=0x0(none)`（没有 runtime）、带 `get-task-allow = true`、没有安全时间戳。这三项都会让公证失败，正好对应「本工程需要改的地方」的第 2 到第 4 条。

## 待实测

这些点没有一手文档能直接回答，需要在分发流水线跑通后验证：

1. 开启 Hardened Runtime 并不加任何 exception 后，Release 版**主机**和**控制端**的 WebRTC 编码、解码、ICE 和 DataChannel 是否全部正常。
2. 首次用 Developer ID 版本时，屏幕录制和辅助功能的列表里是否会同时出现新旧两条同名记录，`tccutil reset` 后是否干净。
3. **主机**在 App Translocation 状态下调用 `SMAppService.mainApp.register()` 的行为，以及移到 `/Applications` 后重新注册的行为。
4. self-hosted runner 上，临时 keychain 加 `set-key-partition-list` 能否让 `codesign` 在无人值守时不弹窗。`docs/agents/symphony.md` 记录过 Codex 沙盒里签名会卡住，GitHub runner 不在这个沙盒里，但也要实测。
